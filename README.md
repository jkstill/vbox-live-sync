# vbox-live-sync

`vbox-live-sync.sh` copies a running VirtualBox VM to another host using
snapshots and `rsync`, then merges the snapshots back on the source. The VM
does not need to be shut down.

## How it works

1. Take a snapshot. This freezes the current disk image, and new writes go to a
   differencing image.
2. `rsync` the VM directory to the target. The first pass is the long one.
3. Repeat for `NUM_SNAPSHOTS` passes. Each later pass mainly sends what changed
   during the previous one.
4. Write a marker file, `.livesync_complete`, on the target.
5. Delete the snapshots taken by this run, newest first, merging them on the
   source.

The target ends up with a **crash-consistent** copy as of the last snapshot.
Writes made after that snapshot are copied mid-write and are not consistent,
which is why a [restore](#restoring-on-the-target) must go back to the snapshot.

If the VM is powered off, aborted or saved, the script does a single `rsync` and
takes no snapshots.

## Requirements

- Source: Bash 4.2+, `VBoxManage`, `rsync`, `ssh`, `flock`, `awk`, `sed`
- Target: `rsync` and an SSH server; VirtualBox is needed only to restore
- Key-based SSH to the target that works without a prompt
- Run as the user that owns the VM, since VirtualBox registers VMs per user
- `LOGDIR` must be writable by that user
- All attached disk images must be inside the VM's directory
- Free space on the source for the snapshots, including saved guest RAM

## Usage

```
vbox-live-sync.sh [-n|--dry-run] [-h|--help] [vm_name]
```

Start with a dry run. It runs the prechecks and `rsync -n`, and changes nothing
on the VM or the target:

```bash
DEST_HOST=backup01 DEST_BASE=/vbox/backup ./vbox-live-sync.sh --dry-run oradb01
```

Then the real run:

```bash
DEST_HOST=backup01 DEST_BASE=/vbox/backup ./vbox-live-sync.sh oradb01
```

The VM's directory name is appended to `DEST_BASE`, so each VM gets its own
directory. Avoid spaces in `DEST_BASE` and the VM directory name.

From cron, only warnings and errors go to stderr; everything goes to the log:

```
0 2 * * 0  DEST_HOST=backup01 LOGDIR=$HOME/vbox-logs /path/to/vbox-live-sync.sh oradb01
```

## Configuration

Set these in the environment, or edit the defaults in the script.

| Variable | Default | Description |
|---|---|---|
| `VM` | `myvm` | VM name or UUID; the command-line argument takes precedence |
| `DEST_HOST` | `backuphost` | Target, as `[user@]host` |
| `DEST_BASE` | `/vbox/backup` | Parent directory on the target |
| `NUM_SNAPSHOTS` | `2` | Maximum snapshot/rsync passes |
| `MIN_DELTA_BYTES` | `0` | Stop early once a pass after the first sends less than this; `0` = never |
| `SNAP_LIVE` | `0` | `0`: VM pauses while its RAM is saved. `1`: VM keeps running, but the snapshot can take very long on busy guests |
| `SNAP_TIMEOUT` | `1800` | Cancel a snapshot that takes longer than this many seconds; `0` = never |
| `HEARTBEAT_SECS` | `60` | Progress log interval while taking a snapshot |
| `SNAP_PREFIX` | `livesync` | Name prefix for this script's snapshots |
| `AUTO_CLEAN_STALE` | `0` | `1`: delete snapshots left by a killed run. `0`: refuse to start |
| `RSYNC_DELETE` | `1` | Mirror deletions to the target |
| `RSYNC_BWLIMIT` | *(empty)* | `rsync` bandwidth limit, such as `50M` |
| `LOGDIR` | `/var/log/vbox_live_sync` | Log and lock file directory |
| `LOG_RETENTION_DAYS` | `30` | Delete this VM's logs older than this |
| `DRY_RUN` | `0` | `1` is the same as `--dry-run` |

## Restoring on the target

Check that `.livesync_complete` exists in the VM's directory. Without it, the
copy is incomplete. The snapshot to restore is on its `restore_snapshot` line.

```bash
cat /vbox/backup/oradb01/.livesync_complete
VBoxManage registervm /vbox/backup/oradb01/oradb01.vbox
VBoxManage snapshot oradb01 restore <restore_snapshot>
VBoxManage discardstate oradb01    # optional: cold boot instead of resuming RAM
VBoxManage startvm oradb01
```

If `restore_snapshot=none`, the VM was not running when copied; skip the
`snapshot restore` step.

The restored VM has the same network identity as the original, so avoid running
both on the same network.

## Limitations

- **There is only one copy per VM, updated in place.** The previous copy stops
  being usable as soon as a new run starts transferring, and a failed run leaves
  it incomplete. Keep other backups if you need history.
- Changes made to the VM on the target are overwritten by the next run.
- Crash-consistent means the guest recovers as it would after a power loss.
  This does not replace application-level backups, such as RMAN for Oracle.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Error, such as a failed snapshot or transfer |
| `2` | Configuration or precheck error |
| `3` | Cleanup failed; manual action needed, see the log |
| `130` | Interrupted by a signal |

The script tries to remove its own snapshots on every exit path, including
Ctrl-C. If it is killed outright (`kill -9`, host crash), look for leftovers:

```bash
VBoxManage snapshot oradb01 list
```

## License

[MIT](LICENSE)
