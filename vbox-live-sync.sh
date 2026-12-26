#!/usr/bin/env bash
#
# vbox-live-sync.sh - Back up a VirtualBox VM to another host with snapshots
#                     and rsync: a level 0 copy followed by incrementals.
#
# MODE=chain (default) - level 0 + incrementals, two alternating target dirs
#   Level 0    : merge any old chain on the source, then take snapshot(s) and
#                rsync into the OTHER target slot (<vmdir>.A / <vmdir>.B), so
#                the previous good copy stays intact until the new one is done.
#                NUM_SNAPSHOTS passes keep the loss window short; all are kept.
#   Incremental: take ONE new snapshot and rsync into the active slot. Frozen
#                images (base, older diffs) are unchanged and skipped by rsync's
#                size+mtime check, so only the new diff, its .sav and the .vbox
#                are read and sent.
#   A level 0 runs when ANY of these is true (whichever comes first):
#     - the chain on the source has MAX_CHAIN snapshots
#     - differencing images total >= MAX_DIFF_PCT % of the base disk size
#     - no chain yet, or the target slot does not match the source chain
#     - --level0 / -0 given
#   Snapshots are never merged on the source except at a level 0, because the
#   target's chain is only valid while the source's frozen images are unchanged.
#
# MODE=full - the original behaviour: snapshot passes, rsync, merge everything
#   back after every run. Target dir is <vmdir> (no .A/.B).
#
# Target side
#   Each slot holds a marker (.livesync_complete) with the snapshot to restore.
#   state=complete : slot is good up to last_snapshot
#   state=updating : an incremental was interrupted; last_snapshot is still
#                    restorable, but prefer the other slot if a restore fails
#   No marker      : slot is incomplete (level 0 in progress or failed)
#   Before syncing, the VM is unregistered on the target if registered there
#   (files are kept), and the run refuses to continue if it is RUNNING there.
#   The ssh user on the target must own the VMs there for this to work.
#
# Restore on target
#   cat /path/<vmdir>.A/.livesync_complete        # pick slot + snapshot
#   VBoxManage registervm /path/<vmdir>.A/<vm>.vbox
#   VBoxManage snapshot <vm> restore <last_snapshot>  # or any older one in chain
#   (Optional: VBoxManage discardstate <vm>  -> cold boot instead of resume)
#   Before the next sync: power off and 'VBoxManage unregistervm <vm>' (no
#   --delete), or let this script unregister it.
#
# Auxiliary scripts (e.g. put databases in and out of backup mode)
#   Only run if the VM is running at the start; otherwise both are skipped.
#   --pre-script runs just before the first snapshot. --post-script runs once
#   the transfer is over, before snapshots are merged back. If the pre-script
#   point was reached, the post-script ALWAYS runs, also after a failure or
#   Ctrl-C. Output is logged with an [AUX] tag.
#   A failing script is only a warning, unless --aux-strict is given.
#
# Usage: vbox-live-sync.sh [-n|--dry-run] [-0|--level0] [--pre-script FILE]
#                          [--post-script FILE] [--aux-strict] [vm_name]
#        Globals below can be overridden from the environment, e.g.
#        MAX_CHAIN=10 DEST_HOST=backup01 vbox-live-sync.sh winvm
#
#   -n, --dry-run   Prechecks, the level 0 / incremental decision, target checks
#                   and an 'rsync -n' to the slot that would be used. Changes
#                   nothing: no snapshots, merges, markers, unregister or mkdir.
#                   rsync reports WHICH files would change, not delta bytes.
#   -0, --level0    Force a level 0 this run (chain mode).
#   --pre-script FILE, --post-script FILE
#                   Executables to run on this host before / after the backup.
#                   They get no arguments and no terminal input.
#   --aux-strict    A failing auxiliary script fails the run: after a failed
#                   pre-script no backup is made; after a failed post-script the
#                   finished backup is kept, but the exit code is 4.
#
# Exit codes: 0 ok, 1 error, 2 config/precheck error, 3 cleanup failed
#             (snapshots left behind or VM state wrong - manual action needed),
#             4 auxiliary script failed (--aux-strict only), 130 interrupted

set -uo pipefail   # deliberately NOT -e: every step is checked explicitly

#------------------------------------------------------------------------------
# Arguments
#------------------------------------------------------------------------------
DRY_RUN="${DRY_RUN:-0}"
FORCE_LEVEL0="${FORCE_LEVEL0:-0}"
ARG_VM=""
while (( $# )); do
    case $1 in
        -n|--dry-run) DRY_RUN=1 ;;
        -0|--level0)  FORCE_LEVEL0=1 ;;
        --pre-script|--post-script)
                      [[ -n ${2:-} ]] || { echo "$1 needs a file name" >&2; exit 2; }
                      if [[ $1 == --pre-script ]]; then PRE_SCRIPT=$2; else POST_SCRIPT=$2; fi
                      shift ;;
        --aux-strict) AUX_STRICT=1 ;;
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
MODE="${MODE:-chain}"                        # chain | full
DEST_HOST="${DEST_HOST:-backuphost}"         # [user@]host
DEST_BASE="${DEST_BASE:-/vbox/backup}"       # parent dir on target (no spaces).
                                             # The VM's own dir name is appended
                                             # (+ .A/.B in chain mode), so
                                             # --delete never touches other VMs.
if [[ -n ${DEST_PATH:-} ]]; then
    echo "DEST_PATH is no longer used; set DEST_BASE (the VM dir name is appended)" >&2
    exit 2
fi
MAX_CHAIN="${MAX_CHAIN:-7}"                  # chain: level 0 at this many snapshots
MAX_DIFF_PCT="${MAX_DIFF_PCT:-30}"           # chain: level 0 when diffs reach this
                                             # % of base disk size (0 = off)
NUM_SNAPSHOTS="${NUM_SNAPSHOTS:-2}"          # snapshot/rsync passes for a level 0
                                             # (chain) or every run (full)
MIN_DELTA_BYTES="${MIN_DELTA_BYTES:-0}"      # stop passes early once one sends
                                             # less than this (0 = never)
SNAP_LIVE="${SNAP_LIVE:-0}"                  # 1 = 'take --live' (VM keeps running
                                             # while RAM is saved; can be very
                                             # slow). 0 = brief pause instead.
SNAP_TIMEOUT="${SNAP_TIMEOUT:-1800}"         # cancel a snapshot TAKE after this
                                             # many seconds (0 = never). Merges
                                             # are never cancelled.
HEARTBEAT_SECS="${HEARTBEAT_SECS:-60}"       # progress log interval for snapshots
TARGET_VBOX="${TARGET_VBOX:-1}"              # 1 = check/unregister VM on target
LOGDIR="${LOGDIR:-/var/log/vbox-live-sync}"
LOG_RETENTION_DAYS="${LOG_RETENTION_DAYS:-30}"
SNAP_PREFIX="${SNAP_PREFIX:-livesync}"       # only snapshots with this prefix are
                                             # ever deleted (letters/digits/_ only)
AUTO_CLEAN_STALE="${AUTO_CLEAN_STALE:-0}"    # 1 = delete leftover full-mode
                                             # snapshots from a killed run
RSYNC_DELETE="${RSYNC_DELETE:-1}"            # mirror deletions (merges rename and
                                             # remove diff files)
RSYNC_BWLIMIT="${RSYNC_BWLIMIT:-}"           # e.g. 50M; empty = unlimited
PRE_SCRIPT="${PRE_SCRIPT:-}"                  # auxiliary scripts; empty = none
POST_SCRIPT="${POST_SCRIPT:-}"
AUX_STRICT="${AUX_STRICT:-0}"                # 1 = a failing auxiliary script
                                             # fails the run
AUX_TIMEOUT="${AUX_TIMEOUT:-600}"            # stop an auxiliary script after this
                                             # many seconds (0 = never)
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15)
MARKER=".livesync_complete"

#------------------------------------------------------------------------------
# Runtime state
#------------------------------------------------------------------------------
RUN_ID="$(date +%Y%m%d%H%M%S)"
LOGFILE="$LOGDIR/${VM}_${RUN_ID}$( (( DRY_RUN )) && echo _dryrun).log"
SRC_DIR=""
SLOT_BASE=""            # $DEST_BASE/<vmdir>
DEST_PATH=""            # dir this run writes to
DEST_SLOT=""            # A or B (chain mode)
VM_UUID=""
START_STATE=""
CHILD_PID=""
CHILD_DESC=""
CHILD_OUT=""
OUT_TAG="OUT"           # log tag for command output; AUX for auxiliary scripts
PRE_REACHED=0           # 1 once the pre-script point is reached: post must run
MERGING=0               # 1 while the in-flight operation is a snapshot merge
LAST_LITERAL=0
FINAL_SNAP=""
RUN_KIND=""             # level0 | incremental | full | offline
TARGET_STATE=""         # what this run did to the target copy so far:
                        # "" (untouched) | incomplete | updating | complete
RUN_SNAPS=()            # snapshots this run attempted to take, in order
SUCCESS=0
TMPFILES=()
declare -A MK=()        # marker fields: MK[A.cycle], MK[B.last_snapshot], ...

RE_CHAIN="^${SNAP_PREFIX}-c[0-9]{14}-[0-9]+\$"
RE_FULL="^${SNAP_PREFIX}-[0-9]{14}-[0-9]+\$"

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
        printf '%(%Y-%m-%d %H:%M:%S)T [%-5s]   %s\n' -1 "$OUT_TAG" "$line"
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
# terminal reaches only this script, which then cancels it in a controlled way.
# Logs a heartbeat with VBoxManage's progress and enforces a timeout.
#   Usage: run_long <label> <timeout_secs|0> <cmd...>
run_long() {
    local label=$1 timeout=$2; shift 2
    local out rc t0=$SECONDS next=$(( SECONDS + HEARTBEAT_SECS ))
    out=$(mktemp) || die "mktemp failed"
    TMPFILES+=("$out")

    log INFO "exec: $*"
    set -m                       # own process group: immune to terminal Ctrl-C
    "$@" >"$out" 2>&1 &
    CHILD_PID=$!
    set +m
    CHILD_DESC="$label"
    CHILD_OUT="$out"

    while kill -0 "$CHILD_PID" 2>/dev/null; do
        sleep 1 & wait $!        # 'wait' lets INT/TERM traps fire immediately
        if (( SECONDS >= next )); then
            log INFO "$label: running $(( SECONDS - t0 ))s, progress: $(tr -d '\r\n' <"$out" | tail -c 40)"
            next=$(( SECONDS + HEARTBEAT_SECS ))
        fi
        if (( timeout > 0 && SECONDS - t0 >= timeout )); then
            log ERROR "$label: exceeded timeout of ${timeout}s"
            stop_child
            break
        fi
    done
    wait "$CHILD_PID" 2>/dev/null; rc=$?
    CHILD_PID=""
    dump_child_out
    if (( rc == 0 )); then
        log INFO "$label: completed in $(( SECONDS - t0 ))s"
    else
        log ERROR "$label: exit $rc after $(( SECONDS - t0 ))s"
    fi
    return "$rc"
}

# Write a run_long command's captured output to the log (once)
dump_child_out() {
    [[ -n $CHILD_OUT ]] || return 0
    if [[ $OUT_TAG == AUX ]]; then
        ( ts_pipe <"$CHILD_OUT" )    # subshell: ts_pipe ignores INT and TERM
    else
        tr '\r' '\n' <"$CHILD_OUT" | sed 's/\.\.\./ /g' | ts_pipe
    fi
    CHILD_OUT=""
}

# Cancel an in-flight run_long operation and wait for it to really finish.
# VBoxManage cancels its pending operation on SIGINT. A merge is not cancelled,
# only waited for, however long it takes.
stop_child() {
    [[ -n $CHILD_PID ]] && kill -0 "$CHILD_PID" 2>/dev/null || return 0
    if (( MERGING )); then
        local rc t0=$SECONDS
        log WARN "Waiting for the merge in progress to finish: $CHILD_DESC (pid $CHILD_PID)"
        while kill -0 "$CHILD_PID" 2>/dev/null; do
            sleep 1
            (( (SECONDS - t0) % 60 == 0 )) && log INFO "Still merging ($(( SECONDS - t0 ))s)"
        done
        wait "$CHILD_PID" 2>/dev/null; rc=$?
        dump_child_out
        (( rc == 0 )) || { log ERROR "$CHILD_DESC: exit $rc"; return 1; }
        log INFO "Merge finished"
        return 0
    fi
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
    dump_child_out
}

die() {
    local rc=1
    if [[ $1 =~ ^[0-9]+$ ]]; then rc=$1; shift; fi
    log ERROR "$*"
    exit "$rc"
}

#------------------------------------------------------------------------------
# Auxiliary scripts
#------------------------------------------------------------------------------
# Run one auxiliary script and log its output and return code.
#   Usage: run_aux <pre-script|post-script> <file>   Returns the script's status
run_aux() {
    local what=$1 file=$2 rc
    log INFO "=== AUXILIARY SCRIPT ($what) START: $file ==="
    OUT_TAG=AUX
    # timeout signals the script's whole process group, also when cancelled
    run_long "auxiliary $what" 0 timeout -k 30 "$AUX_TIMEOUT" "$file" </dev/null
    rc=$?
    OUT_TAG=OUT
    log INFO "=== AUXILIARY SCRIPT ($what) END: return code $rc ==="
    (( rc == 124 && AUX_TIMEOUT > 0 )) && log WARN "Return code 124 usually means AUX_TIMEOUT=${AUX_TIMEOUT}s was exceeded"
    return "$rc"
}

# Call right before the first snapshot. Does nothing unless the VM was running at
# the start.
pre_backup() {
    # Nothing to log on to. PRE_REACHED stays 0, so the post-script is skipped too
    if [[ $START_STATE != running ]]; then
        [[ -n $PRE_SCRIPT$POST_SCRIPT ]] && log WARN "VM is not running: auxiliary scripts skipped"
        return 0
    fi
    PRE_REACHED=1
    [[ -n $PRE_SCRIPT ]] || return 0
    run_aux pre-script "$PRE_SCRIPT" && return 0
    (( AUX_STRICT )) && die 4 "Auxiliary pre-script failed and --aux-strict is set; no backup made"
    log WARN "Auxiliary pre-script failed; continuing with the backup"
}

#------------------------------------------------------------------------------
# Snapshot helpers
#------------------------------------------------------------------------------
# All snapshot names on the VM (any nesting level)
list_snapshots() {
    VBoxManage snapshot "$VM" list --machinereadable 2>/dev/null \
        | sed -n 's/^SnapshotName[-0-9]*="\(.*\)"$/\1/p'
}

# Snapshots matching an ERE, OLDEST first (by run/cycle id, then pass number)
snaps_matching() {
    list_snapshots | grep -E -- "$1" \
        | awk -F- '{print $(NF-1) "\t" $NF "\t" $0}' \
        | sort -k1,1 -k2,2n | cut -f3-
}

# Delete the named snapshots, in the order given. Returns failure count.
# Merges are never timed out: cancelling one half-way is worse than waiting.
# Must run in the main shell (not a pipeline), so cleanup() sees CHILD_PID.
delete_snapshot_list() {
    local snap failed=0
    MERGING=1
    for snap in "$@"; do
        log INFO "Deleting snapshot '$snap' (merging)"
        if ! run_long "delete $snap" 0 VBoxManage snapshot "$VM" delete "$snap"; then
            log ERROR "FAILED to delete snapshot '$snap' - manual cleanup required"
            failed=$((failed + 1))
        fi
    done
    MERGING=0
    return "$failed"
}

take_snapshot() {   # $1 = name, $2 = description
    local args=(snapshot "$VM" take "$1" --description "$2")
    (( SNAP_LIVE )) && [[ $START_STATE == running ]] && args+=(--live)
    RUN_SNAPS+=("$1")        # record BEFORE taking, so cleanup finds it if interrupted
    run_long "snapshot $1" "$SNAP_TIMEOUT" VBoxManage "${args[@]}" || return 1
    FINAL_SNAP=$1
}

# Sum of file sizes (bytes) of disk images in a directory (not recursive)
disk_bytes() {
    find "$1" -maxdepth 1 -type f \( -iname '*.vdi' -o -iname '*.vmdk' \
        -o -iname '*.vhd' -o -iname '*.vhdx' \) -printf '%s\n' 2>/dev/null \
        | awk '{s += $1} END {print s + 0}'
}

#------------------------------------------------------------------------------
# Remote helpers
#------------------------------------------------------------------------------
remote() {   # run a command string on the target, logging output
    run ssh "${SSH_OPTS[@]}" "$DEST_HOST" "$1"
}

remote_out() {   # run a command string on the target, return stdout
    ssh "${SSH_OPTS[@]}" "$DEST_HOST" "$1" 2>/dev/null
}

# Load both slot markers into MK[slot.key]
load_markers() {
    local s line
    for s in A B; do
        while IFS= read -r line; do
            [[ $line == *=* ]] && MK["$s.${line%%=*}"]=${line#*=}
        done < <(remote_out "cat '$SLOT_BASE.$s/$MARKER' 2>/dev/null")
        if [[ -n ${MK[$s.state]:-} ]]; then
            log INFO "Slot $s marker: cycle=${MK[$s.cycle]:-?} last=${MK[$s.last_snapshot]:-?}" \
                     "len=${MK[$s.chain_len]:-?} state=${MK[$s.state]} updated=${MK[$s.updated]:-?}"
        else
            log INFO "Slot $s: no marker (empty or incomplete)"
        fi
    done
}

# Write a marker atomically: $1 slot dir, $2 state, $3 cycle, $4 last snap, $5 len
write_marker() {
    (( DRY_RUN )) && return 0
    remote "printf 'mode=%s\nvm=%s\nuuid=%s\ncycle=%s\nlast_snapshot=%s\nchain_len=%s\nstate=%s\nupdated=%s\nupdated_epoch=%s\n' \
            '$MODE' '$VM' '$VM_UUID' '$3' '$4' '$5' '$2' \"\$(date '+%F %T')\" \"\$(date +%s)\" \
            > '$1/$MARKER.tmp' && mv -f '$1/$MARKER.tmp' '$1/$MARKER'"
}

# Make sure the VM is not registered (and certainly not running) on the target
target_unregister() {
    (( TARGET_VBOX )) || return 0
    local cmd rc
    cmd="command -v VBoxManage >/dev/null || exit 3
         VBoxManage list runningvms 2>/dev/null | grep -qiF '{$VM_UUID}' && exit 4
         if VBoxManage list vms 2>/dev/null | grep -qiF '{$VM_UUID}'; then
             if [ '$DRY_RUN' = 1 ]; then echo 'registered on target (real run would unregister)'; exit 0; fi
             VBoxManage unregistervm '$VM_UUID' && echo 'unregistered on target (files kept)'
         else
             echo 'not registered on target'
         fi"
    remote "$cmd"; rc=$?
    case $rc in
        0) ;;
        3) log WARN "VBoxManage not found on target; registration not checked" ;;
        4) die "VM $VM_UUID is RUNNING on the target - refusing to overwrite its files" ;;
        *) die "Could not check/unregister VM on target (rc=$rc)" ;;
    esac
}

# Dry run: can DEST_PATH be written, or created under its nearest existing parent?
target_dry_check() {
    remote "d='$DEST_PATH'
            [ -d \"\$d\" ] && echo 'target dir exists' || echo 'target dir does not exist (real run creates it)'
            while [ ! -d \"\$d\" ]; do d=\$(dirname \"\$d\"); done
            [ -w \"\$d\" ] || { echo \"\$d is NOT writable\"; exit 1; }
            df -h \"\$d\"" \
        || die "Target check failed for $DEST_PATH"
}

# rsync the VM dir to DEST_PATH. The .vbox files go in a second step without
# --inplace (temp file + rename), so the target never has a half-written .vbox.
do_rsync() {   # $1 = pass label
    local tmp rc
    tmp=$(mktemp) || die "mktemp failed"
    TMPFILES+=("$tmp")

    local common=(-a --stats -e "ssh ${SSH_OPTS[*]}")
    [[ -n $RSYNC_BWLIMIT ]] && common+=(--bwlimit="$RSYNC_BWLIMIT")
    (( DRY_RUN ))           && common+=(--dry-run --itemize-changes)

    local data=("${common[@]}" --inplace --no-whole-file
                --exclude=Logs/ --exclude="$MARKER*" --exclude='*.vbox'
                --exclude='*.vbox-prev' --exclude='*.vbox-tmp')
    (( RSYNC_DELETE )) && data+=(--delete)

    log INFO "rsync ($1): $SRC_DIR/ -> $DEST_HOST:$DEST_PATH/"
    local t0=$SECONDS
    rsync "${data[@]}" "$SRC_DIR/" "$DEST_HOST:$DEST_PATH/" 2>&1 | tee "$tmp" | ts_pipe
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
        log INFO "DRY RUN:   delta transfer sends less); $ndel item(s) would be deleted on target."
        log INFO "DRY RUN:   Itemized changes are in the log ([OUT] lines)."
    else
        LAST_LITERAL=$(awk -F: '/^Literal data:/ {gsub(/[^0-9]/, "", $2); print $2}' "$tmp")
        LAST_LITERAL=${LAST_LITERAL:-0}
    fi

    # Step 2: machine config, atomically
    rsync "${common[@]}" --include='*.vbox' --exclude='*' \
        "$SRC_DIR/" "$DEST_HOST:$DEST_PATH/" 2>&1 | grep -vE '^(Number|Total|Literal|Matched|File list|sent|total|$)' | ts_pipe
    rc=${PIPESTATUS[0]}
    (( rc == 0 )) || { log ERROR "rsync ($1) of .vbox failed, rc=$rc"; return "$rc"; }

    (( DRY_RUN )) || log INFO "rsync ($1) done in $((SECONDS - t0))s, literal data sent: $LAST_LITERAL bytes"
    return 0
}

# Snapshot passes + rsync after each. $1 = name stem, $2 = first index
snapshot_passes() {
    local stem=$1 first=$2 i k
    for (( i = 1; i <= NUM_SNAPSHOTS; i++ )); do
        k=$(( first + i - 1 ))
        log INFO "--- Pass $i/$NUM_SNAPSHOTS: snapshot '${stem}-$k' ---"
        take_snapshot "${stem}-$k" "vbox-live-sync run $RUN_ID $RUN_KIND pass $i" \
            || die "Snapshot '${stem}-$k' failed"
        do_rsync "pass $i" || die "Transfer failed on pass $i"
        if (( i > 1 && MIN_DELTA_BYTES > 0 && LAST_LITERAL < MIN_DELTA_BYTES )); then
            log INFO "Delta $LAST_LITERAL < $MIN_DELTA_BYTES bytes; stopping after pass $i"
            break
        fi
    done
    PASSES_DONE=$(( i > NUM_SNAPSHOTS ? NUM_SNAPSHOTS : i ))
}

#------------------------------------------------------------------------------
# Cleanup - runs on every exit path
#------------------------------------------------------------------------------
vm_state() {
    VBoxManage showvminfo "$VM" --machinereadable 2>/dev/null \
        | sed -n 's/^VMState="\(.*\)"$/\1/p'
}

cleanup() {
    local rc=$? post_failed=0
    trap - EXIT
    trap '' INT TERM          # never interrupt a snapshot merge half-way

    # An interrupted snapshot must be cancelled/finished before we look for it
    if ! stop_child; then
        (( rc == 0 )) && rc=3
        SUCCESS=0
    fi
    OUT_TAG=OUT               # in case an auxiliary script was interrupted

    # Post-script: before the merges below, which can take hours
    if (( PRE_REACHED )) && [[ -n $POST_SCRIPT ]]; then
        # The script may need to log on to the VM, so it must not be paused
        if [[ $START_STATE == running && $(vm_state) == paused ]]; then
            log WARN "VM was running at start but is now paused; resuming"
            run VBoxManage controlvm "$VM" resume
        fi
        trap ':' INT TERM     # still ignored here, but not by the script itself
        run_aux post-script "$POST_SCRIPT" || post_failed=1
        trap '' INT TERM
        (( post_failed && ! AUX_STRICT )) && log WARN "Auxiliary post-script failed; the backup is not affected"
    fi

    # Back out this run's snapshots: always in full mode (that IS the merge),
    # only on failure in chain mode. The retained chain is never touched here.
    if (( ${#RUN_SNAPS[@]} )) && { [[ $MODE == full ]] || (( ! SUCCESS )); }; then
        local present to_delete=() j
        present=$(list_snapshots)
        for (( j = ${#RUN_SNAPS[@]} - 1; j >= 0; j-- )); do
            grep -qxF -- "${RUN_SNAPS[j]}" <<<"$present" && to_delete+=("${RUN_SNAPS[j]}")
        done
        if (( ${#to_delete[@]} )); then
            log INFO "Cleanup: removing snapshot(s) created by this run: ${to_delete[*]}"
            if ! delete_snapshot_list "${to_delete[@]}"; then
                log ERROR "Cleanup incomplete. Check: VBoxManage snapshot $VM list"
                rc=3; SUCCESS=0
            fi
        fi
    fi

    # A cancelled non-live snapshot can leave the VM paused; put it back
    if [[ $START_STATE == running ]] && (( ! DRY_RUN )); then
        local now
        now=$(vm_state)
        if [[ $now == paused ]]; then
            log WARN "VM was running at start but is now paused; resuming"
            run VBoxManage controlvm "$VM" resume || { log ERROR "Resume failed - VM is PAUSED"; rc=3; SUCCESS=0; }
        elif [[ $now != running ]]; then
            log ERROR "VM was running at start but is now '$now' - check it"
            rc=3; SUCCESS=0
        fi
    fi

    # Only now: SUCCESS=0 any earlier would have removed a good chain's snapshots
    if (( post_failed && AUX_STRICT )); then
        log ERROR "Auxiliary post-script failed and --aux-strict is set"
        (( rc == 0 )) && rc=4
        SUCCESS=0
    fi

    rm -f "${TMPFILES[@]}" 2>/dev/null

    if (( SUCCESS && DRY_RUN )); then
        log INFO "DRY RUN complete - nothing was changed on source or target."
    elif (( SUCCESS )); then
        log INFO "SUCCESS ($RUN_KIND). $DEST_HOST:$DEST_PATH restorable to snapshot '${FINAL_SNAP:-<current state: VM was not running>}'."
    elif (( DRY_RUN )); then
        log ERROR "DRY RUN FAILED (rc=$rc) - a real run would fail too. Nothing was changed."
    else
        log ERROR "FAILED (rc=$rc, ${RUN_KIND:-before transfer})."
        case $TARGET_STATE in
            "")         log ERROR "Nothing on the target was changed by this run." ;;
            incomplete) log ERROR "Target copy at $DEST_PATH is INCOMPLETE (no '$MARKER')."
                        [[ $RUN_KIND == level0 ]] && log ERROR "The other slot, if it has a marker, is still there." ;;
            updating)   log ERROR "Slot $DEST_SLOT marked state=updating; its last_snapshot is still restorable." ;;
            complete)   log ERROR "Target copy at $DEST_PATH is complete; see the errors above for what failed." ;;
        esac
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

# Exists from the first merge of a level 0 until that level 0 completes
NEED_LEVEL0="$LOGDIR/.${VM}.need_level0"

trap cleanup EXIT
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM

log INFO "=== vbox-live-sync start: VM=$VM run=$RUN_ID mode=$MODE live=$SNAP_LIVE dest=$DEST_HOST:$DEST_BASE ==="
(( DRY_RUN )) && log INFO "*** DRY RUN: no snapshots, merges or changes to source or target ***"

# --- Prechecks ----------------------------------------------------------------
for cmd in VBoxManage rsync ssh flock awk sed find timeout; do
    command -v "$cmd" >/dev/null || die 2 "Required command not found: $cmd"
done
[[ $MODE == chain || $MODE == full ]]  || die 2 "MODE must be 'chain' or 'full' (got '$MODE')"
[[ $SNAP_PREFIX =~ ^[A-Za-z0-9_]+$ ]]  || die 2 "SNAP_PREFIX may only contain letters, digits and _"
[[ $NUM_SNAPSHOTS =~ ^[1-9][0-9]*$ ]]  || die 2 "NUM_SNAPSHOTS must be >= 1"
[[ $MIN_DELTA_BYTES =~ ^[0-9]+$ ]]     || die 2 "MIN_DELTA_BYTES must be a number"
[[ $MAX_DIFF_PCT =~ ^[0-9]+$ ]]        || die 2 "MAX_DIFF_PCT must be a number"
[[ $MAX_CHAIN =~ ^[1-9][0-9]*$ ]]      || die 2 "MAX_CHAIN must be >= 1"
[[ $AUX_TIMEOUT =~ ^[0-9]+$ ]]         || die 2 "AUX_TIMEOUT must be a number"
[[ $AUX_STRICT == [01] ]]              || die 2 "AUX_STRICT must be 0 or 1"
# A bare file name means the current directory, not a PATH lookup
[[ -z $PRE_SCRIPT  || $PRE_SCRIPT  == */* ]] || PRE_SCRIPT="./$PRE_SCRIPT"
[[ -z $POST_SCRIPT || $POST_SCRIPT == */* ]] || POST_SCRIPT="./$POST_SCRIPT"
for f in "$PRE_SCRIPT" "$POST_SCRIPT"; do
    [[ -z $f ]] && continue
    if [[ ! -f $f || ! -x $f ]]; then
        (( AUX_STRICT )) && die 2 "Auxiliary script not found or not executable: $f"
        log WARN "Auxiliary script not found or not executable: $f"
    elif (( DRY_RUN )); then
        log INFO "DRY RUN: auxiliary script would be run if the VM is running: $f"
    fi
done
if [[ $MODE == chain ]] && (( MAX_CHAIN <= NUM_SNAPSHOTS )); then
    die 2 "MAX_CHAIN ($MAX_CHAIN) must be greater than NUM_SNAPSHOTS ($NUM_SNAPSHOTS), or every run is a level 0"
fi

VMINFO=$(VBoxManage showvminfo "$VM" --machinereadable 2>&1) \
    || die 2 "VM '$VM' not found: $VMINFO"
VMSTATE=$(sed -n 's/^VMState="\(.*\)"$/\1/p' <<<"$VMINFO")
VM_UUID=$(sed -n 's/^UUID="\(.*\)"$/\1/p' <<<"$VMINFO")
CFGFILE=$(sed -n 's/^CfgFile="\(.*\)"$/\1/p' <<<"$VMINFO")
SRC_DIR=$(dirname "$CFGFILE")
[[ -d $SRC_DIR ]]  || die 2 "VM directory not found: $SRC_DIR"
[[ -n $VM_UUID ]]  || die 2 "Could not read VM UUID"
START_STATE=$VMSTATE
DEST_BASE=${DEST_BASE%/}
[[ -n $DEST_BASE ]] || die 2 "DEST_BASE must not be empty or /"
SLOT_BASE="$DEST_BASE/$(basename "$SRC_DIR")"
log INFO "VM state: $VMSTATE, uuid: $VM_UUID, source dir: $SRC_DIR"

# Every attached disk image must live under the VM dir or it won't be copied
while IFS= read -r disk; do
    [[ $disk == "$SRC_DIR"/* ]] || die 2 "Disk outside VM directory, would not be copied: $disk"
    log INFO "Disk: $disk"
done < <(grep -E '^"[^"]+-[0-9]+-[0-9]+"="/' <<<"$VMINFO" \
         | sed 's/^"[^"]*"="\(.*\)"$/\1/' | grep -Ei '\.(vdi|vmdk|vhd|vhdx)$')

case $VMSTATE in
    running|paused|poweroff|aborted|saved) ;;
    *) die 2 "VM in state '$VMSTATE'; refusing to proceed" ;;
esac
[[ $VMSTATE == running ]] || log WARN "VM is NOT running (state: $VMSTATE); the backup will hold it as it was left"

# Leftover full-mode snapshots from a killed run (kill -9, host crash, ...)
STALE=$(snaps_matching "$RE_FULL")
if [[ -n $STALE ]]; then
    log WARN "Leftover snapshots from a previous run: $(tr '\n' ' ' <<<"$STALE")"
    if (( DRY_RUN )); then
        log WARN "DRY RUN: a real run would $( (( AUTO_CLEAN_STALE )) && echo 'delete these first' || echo 'abort here')"
    elif (( AUTO_CLEAN_STALE )); then
        mapfile -t STALE_LIST < <(tac <<<"$STALE")
        delete_snapshot_list "${STALE_LIST[@]}" || die "Could not remove leftover snapshots"
    else
        die 2 "Refusing to continue. Delete them or set AUTO_CLEAN_STALE=1"
    fi
fi

# Target reachable at all
remote "true" || die "Cannot reach target $DEST_HOST over ssh"

#==============================================================================
# MODE=full: snapshot passes, rsync, merge everything back (in cleanup)
#==============================================================================
if [[ $MODE == full ]]; then
    DEST_PATH=$SLOT_BASE
    [[ -n $(snaps_matching "$RE_CHAIN") ]] && \
        log WARN "Chain-mode snapshots exist on this VM; full mode leaves them alone"
    log INFO "Target dir: $DEST_HOST:$DEST_PATH"
    target_unregister
    if (( DRY_RUN )); then
        RUN_KIND=dryrun
        target_dry_check
        if remote_out "[ -d '$DEST_PATH' ]"; then
            do_rsync "dry-run" || die "rsync dry run failed"
        else
            log INFO "DRY RUN: target dir missing, rsync -n skipped (whole VM dir would be copied)"
        fi
        SUCCESS=1; exit 0
    fi
    pre_backup
    TARGET_STATE=incomplete
    remote "mkdir -p '$DEST_PATH' && rm -f '$DEST_PATH/$MARKER'" \
        || die "Cannot prepare target $DEST_HOST:$DEST_PATH"
    if [[ $VMSTATE == running || $VMSTATE == paused ]]; then
        RUN_KIND=full
        snapshot_passes "${SNAP_PREFIX}-${RUN_ID}" 1
    else
        RUN_KIND=offline
        log INFO "VM is not running ($VMSTATE): single rsync, no snapshots needed"
        do_rsync "offline" || die "Transfer failed"
    fi
    write_marker "$DEST_PATH" complete "$RUN_ID" "${FINAL_SNAP:-none}" 0 \
        || die "Transfer done but could not write completion marker"
    TARGET_STATE=complete
    SUCCESS=1
    find "$LOGDIR" -maxdepth 1 -name "${VM}_*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null
    exit 0   # cleanup() merges this run's snapshots
fi

#==============================================================================
# MODE=chain: decide level 0 or incremental
#==============================================================================
mapfile -t CHAIN < <(snaps_matching "$RE_CHAIN")
CHAIN_LEN=${#CHAIN[@]}
CUR_LAST=""; CUR_CYCLE=""; NCYCLES=0
if (( CHAIN_LEN )); then
    CUR_LAST=${CHAIN[CHAIN_LEN-1]}
    CUR_CYCLE=$(awk -F- '{sub(/^c/, "", $(NF-1)); print $(NF-1)}' <<<"$CUR_LAST")
    NCYCLES=$(printf '%s\n' "${CHAIN[@]}" | awk -F- '{print $(NF-1)}' | sort -u | wc -l)
fi
if (( CHAIN_LEN )); then
    log INFO "Source chain: $CHAIN_LEN snapshot(s), cycle $CUR_CYCLE, newest $CUR_LAST"
else
    log INFO "Source chain: none"
fi

load_markers

# Which slot (if any) holds a copy of the current source chain?
ACTIVE=""
for s in A B; do
    if [[ ${MK[$s.mode]:-} == chain && -n $CUR_CYCLE && ${MK[$s.cycle]:-} == "$CUR_CYCLE" ]] \
       && printf '%s\n' "${CHAIN[@]}" | grep -qxF -- "${MK[$s.last_snapshot]:-#}"; then
        ACTIVE=$s
    fi
done

BASE_BYTES=$(disk_bytes "$SRC_DIR")
DIFF_BYTES=$(disk_bytes "$SRC_DIR/Snapshots")
DIFF_PCT=$(( BASE_BYTES > 0 ? DIFF_BYTES * 100 / BASE_BYTES : 0 ))
log INFO "Disk images: base $BASE_BYTES bytes, differencing $DIFF_BYTES bytes (${DIFF_PCT}% of base)"

REASON=""
if   (( FORCE_LEVEL0 ));                 then REASON="forced (--level0)"
elif [[ -e $NEED_LEVEL0 ]];              then REASON="previous level 0 did not finish"
elif (( CHAIN_LEN == 0 ));               then REASON="no chain on source"
elif (( NCYCLES > 1 ));                  then REASON="source has snapshots from $NCYCLES cycles"
elif [[ -z $ACTIVE ]];                   then REASON="no target slot matches source chain (cycle $CUR_CYCLE, newest $CUR_LAST)"
elif (( CHAIN_LEN >= MAX_CHAIN ));       then REASON="chain length $CHAIN_LEN reached MAX_CHAIN=$MAX_CHAIN"
elif (( MAX_DIFF_PCT > 0 && DIFF_PCT >= MAX_DIFF_PCT )); then
                                              REASON="diffs at ${DIFF_PCT}% >= MAX_DIFF_PCT=${MAX_DIFF_PCT}%"
fi

if [[ -n $REASON ]]; then
    RUN_KIND=level0
    # Overwrite the least useful slot: no marker, then updating, then complete;
    # if equal, the older one
    declare -A RANK=([A]=0 [B]=0)
    for s in A B; do
        case ${MK[$s.state]:-} in
            complete) RANK[$s]=2 ;;
            ?*)       RANK[$s]=1 ;;
        esac
    done
    if   (( RANK[A] != RANK[B] )); then DEST_SLOT=$( (( RANK[A] < RANK[B] )) && echo A || echo B)
    elif (( ${MK[A.updated_epoch]:-0} <= ${MK[B.updated_epoch]:-0} )); then DEST_SLOT=A
    else DEST_SLOT=B
    fi
    KEEP_SLOT=$([[ $DEST_SLOT == A ]] && echo B || echo A)
    log INFO "Decision: LEVEL 0 into slot $DEST_SLOT - $REASON"
    [[ -n ${MK[$KEEP_SLOT.state]:-} ]] && log INFO "Slot $KEEP_SLOT (state=${MK[$KEEP_SLOT.state]}) is left untouched"
else
    RUN_KIND=incremental
    DEST_SLOT=$ACTIVE
    log INFO "Decision: INCREMENTAL into slot $DEST_SLOT (chain $CHAIN_LEN/$MAX_CHAIN, diffs ${DIFF_PCT}%)"
fi
DEST_PATH="$SLOT_BASE.$DEST_SLOT"
log INFO "Target dir: $DEST_HOST:$DEST_PATH"

target_unregister

# --- Dry run ------------------------------------------------------------------
if (( DRY_RUN )); then
    if [[ $RUN_KIND == level0 ]]; then
        log INFO "DRY RUN: real run would remove the marker in slot $DEST_SLOT, merge $CHAIN_LEN" \
                 "chain snapshot(s) on the source, then take $NUM_SNAPSHOTS snapshot(s) ${SNAP_PREFIX}-c${RUN_ID}-1..$NUM_SNAPSHOTS"
    else
        log INFO "DRY RUN: real run would take snapshot ${SNAP_PREFIX}-c${CUR_CYCLE}-$(( ${CUR_LAST##*-} + 1 )) and sync slot $DEST_SLOT"
    fi
    target_dry_check
    if remote_out "[ -d '$DEST_PATH' ]"; then
        do_rsync "dry-run" || die "rsync dry run failed"
    else
        log INFO "DRY RUN: slot dir missing, rsync -n skipped (whole VM dir would be copied)"
    fi
    SUCCESS=1; exit 0
fi

# --- Level 0 ------------------------------------------------------------------
if [[ $RUN_KIND == level0 ]]; then
    TARGET_STATE=incomplete
    remote "mkdir -p '$DEST_PATH' && rm -f '$DEST_PATH/$MARKER'" \
        || die "Cannot prepare target slot $DEST_PATH"

    if (( CHAIN_LEN )); then
        log INFO "Merging $CHAIN_LEN chain snapshot(s) on source (newest first)"
        # Until this level 0 completes, frozen images may differ from the slots
        : >"$NEED_LEVEL0" || die "Cannot write $NEED_LEVEL0"
        mapfile -t CHAIN_REV < <(printf '%s\n' "${CHAIN[@]}" | tac)
        delete_snapshot_list "${CHAIN_REV[@]}" \
            || die 3 "Merge of the old chain failed; fix the snapshots on the source before the next run"
    fi

    pre_backup      # after the merge, to keep the time until post-script short
    snapshot_passes "${SNAP_PREFIX}-c${RUN_ID}" 1
    write_marker "$DEST_PATH" complete "$RUN_ID" "$FINAL_SNAP" "$PASSES_DONE" \
        || die "Transfer done but could not write completion marker"
    rm -f "$NEED_LEVEL0"

# --- Incremental --------------------------------------------------------------
else
    pre_backup
    TARGET_STATE=updating
    write_marker "$DEST_PATH" updating "$CUR_CYCLE" "${MK[$DEST_SLOT.last_snapshot]}" "${MK[$DEST_SLOT.chain_len]}" \
        || die "Could not update marker in slot $DEST_SLOT"
    NEW="${SNAP_PREFIX}-c${CUR_CYCLE}-$(( ${CUR_LAST##*-} + 1 ))"
    take_snapshot "$NEW" "vbox-live-sync run $RUN_ID incremental" || die "Snapshot '$NEW' failed"
    do_rsync "incremental" || die "Transfer failed"
    write_marker "$DEST_PATH" complete "$CUR_CYCLE" "$NEW" "$(( CHAIN_LEN + 1 ))" \
        || die "Transfer done but could not write completion marker"
fi

TARGET_STATE=complete
SUCCESS=1
log INFO "Restore on target: VBoxManage registervm $DEST_PATH/$(basename "$CFGFILE") && VBoxManage snapshot $VM restore $FINAL_SNAP"
find "$LOGDIR" -maxdepth 1 -name "${VM}_*.log" -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null
exit 0
