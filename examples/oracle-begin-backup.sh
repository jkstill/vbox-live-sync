#!/usr/bin/env bash
# Pre-script: put databases in backup mode. See oracle-backup-mode.sh.
exec "$(dirname "$0")/oracle-backup-mode.sh" begin
