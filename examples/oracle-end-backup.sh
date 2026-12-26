#!/usr/bin/env bash
# Post-script: take databases out of backup mode. See oracle-backup-mode.sh.
exec "$(dirname "$0")/oracle-backup-mode.sh" end
