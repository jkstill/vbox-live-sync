#!/usr/bin/env bash
#
# oracle-backup-mode.sh - Put every running Oracle database on a server in or
#                         out of backup mode, over ssh.
#
# Usage: ORA_SSH=oracle@dbserver oracle-backup-mode.sh begin|end
#
#   ORA_SSH   [user@]host of the database server. The login must work without a
#             prompt, and the user must be able to run: sqlplus / as sysdba
#
# Running databases are found by their pmon process, so extra /etc/oratab
# entries are ignored. /etc/oratab is only used to look up ORACLE_HOME.
#
# begin  Skips databases that are not open READ WRITE or not in ARCHIVELOG mode,
#        since those cannot be put in backup mode.
# end    Does nothing for databases that are not in backup mode.
# Both switch the logfile afterwards, for each open database they changed.
#
# Exit codes: 0 ok, 1 at least one database failed, 2 usage, 255 ssh failed

set -uo pipefail

ACTION="${1:-}"
[[ $ACTION == begin || $ACTION == end ]] || { echo "Usage: $0 begin|end" >&2; exit 2; }
[[ -n ${ORA_SSH:-} ]] || { echo "Set ORA_SSH to [user@]host of the database server" >&2; exit 2; }

echo "$ACTION backup: $ORA_SSH"

# Everything below runs on the database server
ssh -o BatchMode=yes -o ConnectTimeout=15 "$ORA_SSH" bash -s "$ACTION" <<'REMOTE'
ORATAB=/etc/oratab

sql() {     # run one statement as sysdba in the current ORACLE_SID
    "$ORACLE_HOME/bin/sqlplus" -S -L "/ as sysdba" <<SQL
whenever oserror exit failure
whenever sqlerror exit failure
set heading off feedback off pagesize 0 linesize 200
$1
exit
SQL
}

# Prints STATE:<open mode>:<log mode>:<number of datafiles in backup mode>
db_state() {
    sql "select 'STATE:' || open_mode || ':' || log_mode || ':' ||
         (select count(*) from v\$backup where status = 'ACTIVE') from v\$database;"
}

process_db() {      # $1 = begin|end; uses ORACLE_SID
    local out open_mode log_mode active

    ORACLE_HOME=$(awk -F: -v sid="$ORACLE_SID" '$1 == sid {print $2; exit}' "$ORATAB")
    [[ -n $ORACLE_HOME ]] || { echo "$ORACLE_SID: FAILED - running, but not in $ORATAB"; return 1; }
    export ORACLE_HOME LD_LIBRARY_PATH="$ORACLE_HOME/lib"

    out=$(db_state) || { echo "$ORACLE_SID: FAILED - cannot read database state"; echo "$out"; return 1; }
    IFS=: read -r _ open_mode log_mode active < <(grep '^STATE:' <<<"$out")
    [[ $active =~ ^[0-9]+$ ]] || { echo "$ORACLE_SID: FAILED - unexpected output"; echo "$out"; return 1; }

    if [[ $1 == begin ]]; then
        if [[ $open_mode != "READ WRITE" || $log_mode != ARCHIVELOG ]]; then
            echo "$ORACLE_SID: skipped - $open_mode, $log_mode"
            return 0
        fi
    elif (( active == 0 )); then
        echo "$ORACLE_SID: not in backup mode, nothing to do"
        return 0
    fi

    out=$(sql "alter database $1 backup;") || { echo "$ORACLE_SID: FAILED - $1 backup"; echo "$out"; return 1; }
    echo "$ORACLE_SID: $1 backup ok"

    # Not possible if the database is only mounted (can happen for end)
    [[ $open_mode == "READ WRITE" ]] || return 0
    out=$(sql "alter system switch logfile;") || { echo "$ORACLE_SID: FAILED - switch logfile (after $1 backup, which worked)"; echo "$out"; return 1; }
    echo "$ORACLE_SID: switch logfile ok"
}

main() {
    local pid name sids=() failed=0

    command -v pgrep >/dev/null || { echo "pgrep not found"; return 1; }
    [[ -r $ORATAB ]]            || { echo "Cannot read $ORATAB"; return 1; }
    unset TWO_TASK      # would send sqlplus to another database

    # ora_pmon_<sid> only; ASM is asm_pmon_+ASM
    for pid in $(pgrep -f '^ora_pmon_'); do
        name=$(ps -o args= -p "$pid") || continue
        name=${name#ora_pmon_}
        sids+=("${name%% *}")
    done
    (( ${#sids[@]} )) || { echo "No running databases found"; return 0; }

    for ORACLE_SID in "${sids[@]}"; do
        export ORACLE_SID
        process_db "$1" || failed=$(( failed + 1 ))
    done
    (( failed == 0 )) || { echo "$failed of ${#sids[@]} database(s) failed"; return 1; }
}

main "$1"
exit $?
REMOTE
