#!/usr/bin/env bash
#
# vbox_live_sync.sh - Copy a running VirtualBox VM to another host using a
#                     chain of snapshots + rsync, then merge the snapshots back.
#
# How it works
#   Pass 1: take snapshot 1  -> base disk frozen   -> rsync (long, full copy)
#   Pass 2: take snapshot 2  -> diff 1 frozen      -> rsync (short, delta only)
#   ...
#   Pass N: take snapshot N  -> diff N-1 frozen    -> rsync (shortest)
#   Delete all snapshots taken by this run (newest first): live merge on source.
#
#   After pass N the target holds a crash-consistent disk chain as of snapshot N.
#   The current-state diff (written after snapshot N) is copied mid-write and is
#   NOT consistent; it is discarded on the target by restoring snapshot N.
#
# Restore on target (the name to use is written to the marker file):
#   VBoxManage registervm /path/to/VM/<vm>.vbox
#   VBoxManage snapshot <vm> restore <snapshot-name>
#   (Optional: VBoxManage discardstate <vm>  -> cold boot instead of resuming RAM)
#
# Usage: vbox_live_sync.sh [-n|--dry-run] [vm_name]
#        Any global below can be overridden from the environment, e.g.
#        NUM_SNAPSHOTS=3 DEST_HOST=backup01 vbox_live_sync.sh oradb01
#
#   -n, --dry-run   Run all prechecks and an 'rsync -n' of the VM directory.
#                   Changes nothing on source or target: no snapshots, no
#                   mkdir, no marker changes, no deletes. Also DRY_RUN=1.
#                   Note: rsync can only report WHICH files would change
#                   (and which would be deleted), not how many bytes the
#                   delta algorithm would actually send for the .vdi.
#
# Exit codes: 0 ok, 1 error, 2 config/precheck error, 3 cleanup failed
#             (snapshots left behind - manual action needed), 130 interrupted

set -uo pipefail   # deliberately NOT -e: every step is checked explicitly

#------------------------------------------------------------------------------
# Arguments
#------------------------------------------------------------------------------
DRY_RUN="${DRY_RUN:-0}"
ARG_VM=""
while (( $# )); do
    case $1 in
        -n|--dry-run) DRY_RUN=1 ;;
        -h|--help)    sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
        -*)           echo "Unknown option: $1" >&2; exit 2 ;;
        *)            [[ -z $ARG_VM ]] || { echo "Only one VM name allowed" >&2; exit 2; }
                      ARG_VM=$1 ;;
    esac
    shift
done

#------------------------------------------------------------------------------
# Globals
#------------------------------------------------------------------------------
VM="${ARG_VM:-${VM:-myvm}}"                  # VM name or UUID
DEST_HOST="${DEST_HOST:-backuphost}"         # [user@]host
DEST_BASE="${DEST_BASE:-/vbox/backup}"       # parent dir on target (no spaces).
                                             # The VM's own directory name is
                                             # appended, so --delete can never
                                             # touch other VMs under DEST_BASE.
if [[ -n ${DEST_PATH:-} ]]; then
    echo "DEST_PATH is no longer used; set DEST_BASE (the VM dir name is appended)" >&2
    exit 2
fi
SNAP_LIVE="${SNAP_LIVE:-0}"                  # 1 = 'take --live' (VM keeps running
                                             # while RAM is saved; can take very
                                             # long on DB guests). 0 = VM pauses
                                             # for the RAM save, then resumes.
SNAP_TIMEOUT="${SNAP_TIMEOUT:-1800}"         # cancel a snapshot taking longer
                                             # than this many seconds (0 = never)
HEARTBEAT_SECS="${HEARTBEAT_SECS:-60}"       # progress log interval for snapshots
NUM_SNAPSHOTS="${NUM_SNAPSHOTS:-2}"          # max snapshot/rsync passes (>=1)
MIN_DELTA_BYTES="${MIN_DELTA_BYTES:-0}"      # stop early once a pass sends less
                                             # than this many bytes (0 = never)
LOGDIR="${LOGDIR:-/var/log/vbox_live_sync}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-30}"
SNAP_PREFIX="${SNAP_PREFIX:-livesync}"       # only snapshots with this prefix
                                             # are ever deleted by this script
AUTO_CLEAN_STALE="${AUTO_CLEAN_STALE:-0}"    # 1 = delete leftover snapshots from
                                             # a previous killed run; 0 = abort
RSYNC_DELETE="${RSYNC_DELETE:-1}"            # mirror deletions (needed when a
                                             # merge renames the disk file)
RSYNC_BWLIMIT="${RSYNC_BWLIMIT:-}"           # e.g. 50M; empty = unlimited
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
MARKER=".livesync_complete"                  # written on target only on success

#------------------------------------------------------------------------------
# Runtime state
#------------------------------------------------------------------------------
RUN_ID="$(date +%Y%m%d%H%M%S)"
LOGFILE="$LOGDIR/${VM}_${RUN_ID}$( (( DRY_RUN )) && echo _dryrun).log"
SRC_DIR=""
DEST_PATH=""
START_STATE=""
CHILD_PID=""
CHILD_DESC=""
LAST_LITERAL=0
FINAL_SNAP=""
SUCCESS=0
TMPFILES=()

#------------------------------------------------------------------------------
# Logging
#------------------------------------------------------------------------------
log() {
    local lvl=$1; shift
    local line
    printf -v line '%(%Y-%m-%d %H:%M:%S)T [%-5s] %s' -1 "$lvl" "$*"
    printf '%s\n' "$line" >>"$LOGFILE"
    # Console: everything when interactive, only WARN/ERROR otherwise (cron mail)
    if [[ -t 2 || $lvl == WARN || $lvl == ERROR ]]; then
        printf '%s\n' "$line" >&2
    fi
}

# Timestamp each line of command output into the log
ts_pipe() {
    trap '' INT TERM    # the logger must outlive a Ctrl-C so final output is kept
    local line
    while IFS= read -r line || [[ -n $line ]]; do
        printf '%(%Y-%m-%d %H:%M:%S)T [OUT  ]   %s\n' -1 "$line"
    done >>"$LOGFILE"
}

# Run a command, log it and its output, return its exit status
run() {
    log INFO "exec: $*"
    "$@" 2>&1 | ts_pipe
    local rc=${PIPESTATUS[0]}
    (( rc == 0 )) || log ERROR "exit $rc from: $*"
    return "$rc"
}

# Run a long VBoxManage operation in its own process group, so a Ctrl-C on the
# terminal reaches only this script, which then cancels the operation in a
# controlled way. Logs a heartbeat with VBoxManage's progress and enforces
# SNAP_TIMEOUT.   Usage: run_long <label> <cmd...>
run_long() {
    local label=$1; shift
    local out rc t0=$SECONDS next=$(( SECONDS + HEARTBEAT_SECS ))
    out=$(mktemp) || die "mktemp failed"
    TMPFILES+=("$out")

    log INFO "exec: $*"
    set -m                       # own process group: immune to terminal Ctrl-C
    "$@" >"$out" 2>&1 &
    CHILD_PID=$!
    set +m
    CHILD_DESC="$label"

    while kill -0 "$CHILD_PID" 2>/dev/null; do
        sleep 1 & wait $!        # 'wait' lets INT/TERM traps fire immediately
        if (( SECONDS >= next )); then
            log INFO "$label: running $(( SECONDS - t0 ))s, progress: $(tr -d '\r\n' <"$out" | tail -c 40)"
            next=$(( SECONDS + HEARTBEAT_SECS ))
        fi
        if (( SNAP_TIMEOUT > 0 && SECONDS - t0 >= SNAP_TIMEOUT )); then
            log ERROR "$label: exceeded SNAP_TIMEOUT=${SNAP_TIMEOUT}s"
            stop_child
            break
        fi
    done
    wait "$CHILD_PID" 2>/dev/null; rc=$?
    CHILD_PID=""

    tr '\r' '\n' <"$out" | sed 's/\.\.\./ /g' | ts_pipe
    if (( rc == 0 )); then
        log INFO "$label: completed in $(( SECONDS - t0 ))s"
    else
        log ERROR "$label: exit $rc after $(( SECONDS - t0 ))s"
    fi
    return "$rc"
}

# Cancel an in-flight run_long operation and wait for it to really finish.
# VBoxManage cancels its pending operation (snapshot take/delete) on SIGINT.
stop_child() {
    [[ -n $CHILD_PID ]] && kill -0 "$CHILD_PID" 2>/dev/null || return 0
    log WARN "Cancelling in-flight operation: $CHILD_DESC (pid $CHILD_PID)"
    kill -INT "$CHILD_PID" 2>/dev/null
    local waited=0
    while kill -0 "$CHILD_PID" 2>/dev/null && (( waited < 900 )); do
        sleep 1; waited=$(( waited + 1 ))
        (( waited % 60 == 0 )) && log INFO "Waiting for cancel to finish (${waited}s)"
    done
    if kill -0 "$CHILD_PID" 2>/dev/null; then
        log ERROR "Operation did not stop within 900s; it may still complete in VBoxSVC."
        log ERROR "Check later: VBoxManage snapshot $VM list ; VBoxManage showvminfo $VM | grep State"
        return 1
    fi
    log INFO "In-flight operation stopped"
}

die() {
    local rc=1
    if [[ $1 =~ ^[0-9]+$ ]]; then rc=$1; shift; fi
    log ERROR "$*"
    exit "$rc"
}

#------------------------------------------------------------------------------
# Snapshot helpers
#------------------------------------------------------------------------------
# All snapshot names on the VM (any nesting level)
list_snapshots() {
    VBoxManage snapshot "$VM" list --machinereadable 2>/dev/null \
        | sed -n 's/^SnapshotName[-0-9]*="\(.*\)"$/\1/p'
}

# Snapshots matching a prefix, newest (highest trailing pass number) first
snaps_with_prefix() {
    list_snapshots | grep -F -- "$1" \
        | awk -F- '{print $NF "\t" $0}' | sort -k1,1nr | cut -f2-
}

delete_snapshots() {   # $1 = prefix; returns number of failed deletes
    local prefix=$1 snap failed=0
    while IFS= read -r snap; do
        [[ -n $snap ]] || continue
        log INFO "Deleting snapshot '$snap' (merging into parent)"
        if ! run VBoxManage snapshot "$VM" delete "$snap"; then
            log ERROR "FAILED to delete snapshot '$snap' - manual cleanup required"
            failed=$((failed + 1))
        fi
    done < <(snaps_with_prefix "$prefix")
    return "$failed"
}

#------------------------------------------------------------------------------
# Remote helpers
#------------------------------------------------------------------------------
remote() {   # run a command string on the target
    run ssh "${SSH_OPTS[@]}" "$DEST_HOST" "$1"
}

do_rsync() {   # $1 = pass label
    local tmp rc
    tmp=$(mktemp) || die "mktemp failed"
    TMPFILES+=("$tmp")

    local args=(-a --inplace --no-whole-file --stats
                --exclude=Logs/ --exclude="$MARKER"
                -e "ssh ${SSH_OPTS[*]}")
    (( RSYNC_DELETE ))   && args+=(--delete)
    [[ -n $RSYNC_BWLIMIT ]] && args+=(--bwlimit="$RSYNC_BWLIMIT")
    (( DRY_RUN ))        && args+=(--dry-run --itemize-changes)

    log INFO "rsync ($1): $SRC_DIR/ -> $DEST_HOST:$DEST_PATH/"
    local t0=$SECONDS
    rsync "${args[@]}" "$SRC_DIR/" "$DEST_HOST:$DEST_PATH/" 2>&1 | tee "$tmp" | ts_pipe
    rc=${PIPESTATUS[0]}

    case $rc in
        0)  ;;
        24) log WARN "rsync ($1): some source files vanished during transfer (rc 24)" ;;
        *)  log ERROR "rsync ($1) failed, rc=$rc"; return "$rc" ;;
    esac

    if (( DRY_RUN )); then
        local tsize ndel
        tsize=$(awk -F: '/^Total transferred file size:/ {gsub(/[^0-9]/, "", $2); print $2}' "$tmp")
        ndel=$(grep -c '^\*deleting' "$tmp")
        log INFO "DRY RUN: files that would be updated total ${tsize:-0} bytes (upper bound;"
        log INFO "DRY RUN:   delta transfer will send less); $ndel item(s) would be deleted on target."
        log INFO "DRY RUN:   Itemized changes are in the log above ([OUT] lines)."
        return 0
    fi

    LAST_LITERAL=$(awk -F: '/^Literal data:/ {gsub(/[^0-9]/, "", $2); print $2}' "$tmp")
    LAST_LITERAL=${LAST_LITERAL:-0}
    log INFO "rsync ($1) done in $((SECONDS - t0))s, literal data sent: $LAST_LITERAL bytes"
    return 0
}

#------------------------------------------------------------------------------
# Cleanup - runs on every exit path
#------------------------------------------------------------------------------
cleanup() {
    local rc=$?
    trap - EXIT
    trap '' INT TERM          # never interrupt a snapshot merge half-way

    # An interrupted snapshot must be cancelled/finished before we look for it
    if ! stop_child; then
        (( rc == 0 )) && rc=3
        SUCCESS=0
    fi

    log INFO "Cleanup: removing snapshots created by this run (${SNAP_PREFIX}-${RUN_ID}-*)"
    if ! delete_snapshots "${SNAP_PREFIX}-${RUN_ID}-"; then
        log ERROR "Cleanup incomplete. Check: VBoxManage snapshot $VM list"
        (( rc == 0 )) && rc=3
        SUCCESS=0
    fi

    # A cancelled non-live snapshot can leave the VM paused; put it back
    if [[ $START_STATE == running ]] && (( ! DRY_RUN )); then
        local now
        now=$(VBoxManage showvminfo "$VM" --machinereadable 2>/dev/null \
              | sed -n 's/^VMState="\(.*\)"$/\1/p')
        if [[ $now == paused ]]; then
            log WARN "VM was running at start but is now paused; resuming"
            run VBoxManage controlvm "$VM" resume || { log ERROR "Resume failed - VM is PAUSED"; rc=3; SUCCESS=0; }
        elif [[ $now != running ]]; then
            log ERROR "VM was running at start but is now '$now' - check it"
            rc=3; SUCCESS=0
        fi
    fi

    rm -f "${TMPFILES[@]}" 2>/dev/null

    if (( SUCCESS && DRY_RUN )); then
        log INFO "DRY RUN complete - prechecks passed; nothing was changed on source or target."
    elif (( SUCCESS )); then
        log INFO "SUCCESS. Target consistent as of snapshot '${FINAL_SNAP:-<none: VM was not running>}'."
    elif (( DRY_RUN )); then
        log ERROR "DRY RUN FAILED (rc=$rc) - a real run would fail too. Nothing was changed."
    else
        log ERROR "FAILED (rc=$rc). Target copy at $DEST_HOST:$DEST_PATH is INCOMPLETE - no '$MARKER' written."
    fi
    log INFO "Log: $LOGFILE"
    exit "$rc"
}

on_signal() {
    log ERROR "Received signal $1 - backing out"
    exit 130
}

#------------------------------------------------------------------------------
# Main
#------------------------------------------------------------------------------
mkdir -p "$LOGDIR" || { echo "Cannot create LOGDIR $LOGDIR" >&2; exit 2; }
: >>"$LOGFILE"     || { echo "Cannot write $LOGFILE" >&2; exit 2; }

# Single instance per VM
exec 9>"$LOGDIR/.${VM}.lock"
flock -n 9 || die 2 "Another run for VM '$VM' is in progress"

trap cleanup EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM

log INFO "=== vbox_live_sync start: VM=$VM run=$RUN_ID passes=$NUM_SNAPSHOTS live=$SNAP_LIVE dest=$DEST_HOST:$DEST_BASE/<vmdir> ==="
(( DRY_RUN )) && log INFO "*** DRY RUN: no snapshots, no changes to source or target ***"

# --- Prechecks ----------------------------------------------------------------
for cmd in VBoxManage rsync ssh flock awk sed; do
    command -v "$cmd" >/dev/null || die 2 "Required command not found: $cmd"
done
[[ $NUM_SNAPSHOTS =~ ^[1-9][0-9]*$ ]] || die 2 "NUM_SNAPSHOTS must be >= 1 (got '$NUM_SNAPSHOTS')"
[[ $MIN_DELTA_BYTES =~ ^[0-9]+$ ]]    || die 2 "MIN_DELTA_BYTES must be a number"

VMINFO=$(VBoxManage showvminfo "$VM" --machinereadable 2>&1) \
    || die 2 "VM '$VM' not found: $VMINFO"

VMSTATE=$(sed -n 's/^VMState="\(.*\)"$/\1/p' <<<"$VMINFO")
CFGFILE=$(sed -n 's/^CfgFile="\(.*\)"$/\1/p' <<<"$VMINFO")
SRC_DIR=$(dirname "$CFGFILE")
[[ -d $SRC_DIR ]] || die 2 "VM directory not found: $SRC_DIR"
START_STATE=$VMSTATE
DEST_BASE=${DEST_BASE%/}
[[ -n $DEST_BASE ]] || die 2 "DEST_BASE must not be empty or /"
DEST_PATH="$DEST_BASE/$(basename "$SRC_DIR")"
log INFO "VM state: $VMSTATE, source dir: $SRC_DIR"
log INFO "Target dir: $DEST_HOST:$DEST_PATH"

# Every attached disk image must live under the VM dir or it won't be copied
while IFS= read -r disk; do
    [[ $disk == "$SRC_DIR"/* ]] || die 2 "Disk outside VM directory, would not be copied: $disk"
    log INFO "Disk: $disk"
done < <(grep -E '^"[^"]+-[0-9]+-[0-9]+"="/' <<<"$VMINFO" \
         | sed 's/^"[^"]*"="\(.*\)"$/\1/' | grep -Ei '\.(vdi|vmdk|vhd|vhdx)$')

# Leftover snapshots from a killed run (kill -9, host crash, ...)
STALE=$(snaps_with_prefix "${SNAP_PREFIX}-")
if [[ -n $STALE ]]; then
    log WARN "Leftover snapshots from a previous run: $(tr '\n' ' ' <<<"$STALE")"
    if (( DRY_RUN )); then
        log WARN "DRY RUN: a real run would $( (( AUTO_CLEAN_STALE )) && echo 'delete these first' || echo 'abort here')"
    elif (( AUTO_CLEAN_STALE )); then
        delete_snapshots "${SNAP_PREFIX}-" || die "Could not remove leftover snapshots"
    else
        die 2 "Refusing to continue. Delete them or set AUTO_CLEAN_STALE=1"
    fi
fi

# Target reachable, dir exists, invalidate previous completion marker
if (( DRY_RUN )); then
    remote "if [ -d '$DEST_PATH' ]; then echo 'target dir exists'; \
            [ -w '$DEST_PATH' ] || { echo 'target dir NOT writable'; exit 1; }; \
            [ -f '$DEST_PATH/$MARKER' ] && cat '$DEST_PATH/$MARKER'; \
            else echo 'target dir does not exist (real run will create it)'; fi; df -h \"\$(dirname '$DEST_PATH')\"" \
        || die "Target check failed for $DEST_HOST:$DEST_PATH"
else
    remote "mkdir -p '$DEST_PATH' && rm -f '$DEST_PATH/$MARKER'" \
        || die "Cannot prepare target $DEST_HOST:$DEST_PATH"
fi

# --- Transfer -----------------------------------------------------------------
if (( DRY_RUN )); then
    case $VMSTATE in
        running|paused) log INFO "DRY RUN: real run would take up to $NUM_SNAPSHOTS snapshot(s)" \
                                 "(${SNAP_PREFIX}-${RUN_ID}-1..$NUM_SNAPSHOTS), rsync after each, then merge" ;;
        poweroff|aborted|saved) log INFO "DRY RUN: VM is $VMSTATE; real run would do one rsync, no snapshots" ;;
        *) die 2 "VM in state '$VMSTATE'; a real run would refuse to proceed" ;;
    esac
    do_rsync "dry-run" || die "rsync dry run failed"
    SUCCESS=1
    exit 0
fi

case $VMSTATE in
    running|paused)
        for (( i = 1; i <= NUM_SNAPSHOTS; i++ )); do
            SNAP="${SNAP_PREFIX}-${RUN_ID}-${i}"
            log INFO "--- Pass $i/$NUM_SNAPSHOTS: taking snapshot '$SNAP' ---"
            take_args=(snapshot "$VM" take "$SNAP" --description "vbox_live_sync run $RUN_ID pass $i")
            (( SNAP_LIVE )) && take_args+=(--live)
            run_long "snapshot $SNAP" VBoxManage "${take_args[@]}" \
                || die "Snapshot '$SNAP' failed"
            FINAL_SNAP=$SNAP

            do_rsync "pass $i" || die "Transfer failed on pass $i"

            if (( i > 1 && MIN_DELTA_BYTES > 0 && LAST_LITERAL < MIN_DELTA_BYTES )); then
                log INFO "Delta $LAST_LITERAL < $MIN_DELTA_BYTES bytes; stopping after pass $i"
                break
            fi
        done
        ;;
    poweroff|aborted|saved)
        log INFO "VM is not running ($VMSTATE): single rsync, no snapshots needed"
        do_rsync "offline" || die "Transfer failed"
        ;;
    *)
        die 2 "VM in state '$VMSTATE'; refusing to proceed"
        ;;
esac

# --- Mark target complete -----------------------------------------------------
remote "printf 'run=%s\nvm=%s\nstate=%s\nrestore_snapshot=%s\ncompleted=%s\n' \
        '$RUN_ID' '$VM' '$VMSTATE' '${FINAL_SNAP:-none}' \"\$(date '+%F %T')\" \
        > '$DEST_PATH/$MARKER'" \
    || die "Transfer done but could not write completion marker"

SUCCESS=1
log INFO "Transfer complete; merging snapshots on source"

# Log retention
find "$LOGDIR" -maxdepth 1 -name "${VM}_*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null

exit 0   # cleanup() deletes this run's snapshots (the merge) and reports
