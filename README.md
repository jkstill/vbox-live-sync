# vbox-live-sync

`vbox-live-sync.sh` backs up a VirtualBox VM to another host using snapshots and
`rsync`: a full (level 0) copy followed by incrementals. The VM does not need to
be shut down.

Each backup is **crash-consistent** as of its last snapshot. Writes made after
that snapshot are copied mid-write and are not consistent, which is why a
[restore](#restoring-on-the-target) must go back to a snapshot.

## Modes

### `MODE=chain` (default)

Backups alternate between two directories (slots) on the target, `<vmdir>.A` and
`<vmdir>.B`.

- **Level 0** merges the old snapshot chain on the source, takes new snapshots,
  and copies the VM into the *other* slot. The previous backup stays intact. If one
  slot is incomplete or was interrupted, that is the one overwritten.
- **Incremental** takes one new snapshot and syncs the current slot. Disk images
  that are already frozen have not changed, so `rsync` skips them.

A level 0 runs when any of these is true; otherwise the run is an incremental:

- The source has no chain, or no slot on the target matches it
- The chain has reached `MAX_CHAIN` snapshots
- Differencing images total at least `MAX_DIFF_PCT` % of the base disk size
- You ask for one with `--level0`
- The previous level 0 did not finish after it started merging the old chain

With the defaults, a level 0 creates 2 snapshots and up to 5 incrementals follow
before the next level 0.

**Snapshots stay on the source between runs.** Don't delete or merge the
`livesync-c...` snapshots yourself; the backup chain depends on them.

### `MODE=full`

Takes `NUM_SNAPSHOTS` snapshots with an `rsync` after each, then merges them all
back on the source. Every run updates the same target directory, `<vmdir>`, in
place, so the previous copy is unusable from the moment a run starts until it
finishes. If the VM is not running, it does one `rsync` with no snapshots.

## Requirements

- Source: Bash 4.2+, `VBoxManage`, `rsync`, `ssh`, `flock`, `awk`, `sed`, `find`,
  `timeout`
- Target: `rsync` and an SSH server; VirtualBox is needed only to restore
- Key-based SSH to the target that works without a prompt
- Run as the user that owns the VM, since VirtualBox registers VMs per user. If
  you register VMs on the target, the SSH user must own them there
- `LOGDIR` must be writable by the user running the script
- All attached disk images must be inside the VM's directory

Disk space in chain mode:

- Target: room for two full copies of the VM, plus their snapshots
- Source: room for up to `MAX_CHAIN` snapshots. For a running VM, each includes
  its saved RAM, which `MAX_DIFF_PCT` does not count

## Usage

```
vbox-live-sync.sh [-n|--dry-run] [-0|--level0] [--pre-script FILE]
                  [--post-script FILE] [--aux-strict] [-h|--help] [vm_name]
```

| Option | Description |
|---|---|
| `-n`, `--dry-run` | Run the prechecks, show the level 0 or incremental decision, and do an `rsync -n`. Changes nothing on the VM or the target |
| `-0`, `--level0` | Force a level 0 (chain mode) |
| `--pre-script FILE` | Run this [auxiliary script](#auxiliary-scripts) before the backup |
| `--post-script FILE` | Run this auxiliary script after the backup |
| `--aux-strict` | Fail the run if an auxiliary script fails |
| `-h`, `--help` | Show the help text |

Start with a dry run, then do the real one:

```bash
export DEST_HOST=backup01 DEST_BASE=/vbox/backup
./vbox-live-sync.sh --dry-run oradb01
./vbox-live-sync.sh oradb01
```

Nightly from cron. Only warnings and errors go to stderr; everything goes to the
log:

```
0 2 * * *  DEST_HOST=backup01 LOGDIR=$HOME/vbox-logs /path/to/vbox-live-sync.sh oradb01
```

## Auxiliary scripts

Use these to prepare the guest for a backup, for example to put Oracle databases
in backup mode and take them out again afterwards:

```bash
./vbox-live-sync.sh --pre-script ./begin-backup.sh --post-script ./end-backup.sh oradb01
```

- The scripts run on the source host, as the user running the backup. They must
  be executable, and get no arguments and no terminal input, so any logon must
  work without a prompt.
- **The pre-script** runs just before the first snapshot. In a level 0, that is
  after the old chain has been merged.
- **The post-script** runs once the transfer is over, before full mode merges its
  snapshots. If the backup got as far as the pre-script, the post-script always
  runs, even if the pre-script or the backup failed or you pressed Ctrl-C. It
  must therefore cope with databases that are not in backup mode. It cannot run
  if the backup script is killed outright (`kill -9`, host crash).
- If the VM is not running at the start, both scripts are skipped with a warning,
  since they could not log on to it. This does not count as a failure, even with
  `--aux-strict`.
- A dry run only checks that they exist and are executable.
- A script still running after `AUX_TIMEOUT` seconds is stopped and counts as
  failed.

Any return code other than 0 is a failure. By default that logs a warning and the
backup continues. With `--aux-strict`:

- If the pre-script fails, no backup is made and the exit code is 4.
- If the post-script fails, the finished backup is kept, but the exit code is 4.

In the log, script output is tagged `[AUX  ]`, between start and end lines. It is
written when the script ends, so the times on those lines are not when each line
was printed:

```
2026-12-26 02:00:07 [INFO ] === AUXILIARY SCRIPT (pre-script) START: ./begin-backup.sh ===
2026-12-26 02:00:12 [AUX  ]   Database altered.
2026-12-26 02:00:12 [INFO ] === AUXILIARY SCRIPT (pre-script) END: return code 0 ===
```

### Oracle example

`examples/` has a pair of scripts that put the Oracle databases on a server in
and out of backup mode over SSH. Set `ORA_SSH` to the database server:

```bash
export ORA_SSH=oracle@oradb01
./vbox-live-sync.sh --pre-script examples/oracle-begin-backup.sh \
                    --post-script examples/oracle-end-backup.sh oradb01
```

Both call `oracle-backup-mode.sh`, so keep the three files together. Try them by
hand before using them in a backup.

- The SSH user must log on without a prompt and be able to run
  `sqlplus / as sysdba`.
- Databases are found by their running `pmon` process, so extra `/etc/oratab`
  entries are ignored. A running database must be listed there under its SID,
  since that is where its `ORACLE_HOME` comes from.
- Databases not open `READ WRITE`, or not in `ARCHIVELOG` mode, are skipped.
- After each successful begin or end on an open database, the script runs
  `alter system switch logfile`. A failed switch counts as a failure.
- One database failing does not stop the others, but the script returns 1.
- The end script takes a database out of backup mode no matter what put it there.

The restored databases were in backup mode when the snapshot was taken, so
expect `startup` on the copy to stop with `ORA-10873`. This is normal. The
database is left mounted; take it out of backup mode and open it:

```sql
alter database end backup;
alter database open;
```

## Configuration

Set these in the environment, or edit the defaults in the script.

| Variable | Default | Description |
|---|---|---|
| `VM` | `myvm` | VM name or UUID; the command-line argument takes precedence |
| `MODE` | `chain` | `chain` or `full` |
| `DEST_HOST` | `backuphost` | Target, as `[user@]host` |
| `DEST_BASE` | `/vbox/backup` | Parent directory on the target, without spaces |
| `MAX_CHAIN` | `7` | Chain mode: level 0 once the chain has this many snapshots. Must be greater than `NUM_SNAPSHOTS` |
| `MAX_DIFF_PCT` | `30` | Chain mode: level 0 once differencing images reach this % of the base disk size; `0` = off |
| `NUM_SNAPSHOTS` | `2` | Snapshot/rsync passes for a level 0, or for every run in full mode |
| `MIN_DELTA_BYTES` | `0` | Stop those passes early once one after the first sends less than this; `0` = never |
| `SNAP_LIVE` | `0` | `0`: VM pauses while its RAM is saved. `1`: VM keeps running, but the snapshot can be very slow |
| `SNAP_TIMEOUT` | `1800` | Cancel taking a snapshot after this many seconds; `0` = never. Does not apply to merges |
| `HEARTBEAT_SECS` | `60` | Progress log interval for snapshots and merges |
| `PRE_SCRIPT` | *(empty)* | Same as `--pre-script` |
| `POST_SCRIPT` | *(empty)* | Same as `--post-script` |
| `AUX_STRICT` | `0` | `1` is the same as `--aux-strict` |
| `AUX_TIMEOUT` | `600` | Stop an auxiliary script after this many seconds; `0` = never |
| `TARGET_VBOX` | `1` | Check for the VM in VirtualBox on the target and unregister it. Set to `0` if the target has no VirtualBox, to avoid a warning on every run |
| `SNAP_PREFIX` | `livesync` | Name prefix for this script's snapshots; letters, digits and `_` only |
| `AUTO_CLEAN_STALE` | `0` | `1`: delete full-mode snapshots left by a killed run. `0`: refuse to start |
| `RSYNC_DELETE` | `1` | Mirror deletions to the target |
| `RSYNC_BWLIMIT` | *(empty)* | `rsync` bandwidth limit, such as `50M` |
| `LOGDIR` | `/var/log/vbox-live-sync` | Log and lock file directory |
| `LOG_RETENTION_DAYS` | `30` | Delete this VM's logs older than this |
| `DRY_RUN` | `0` | `1` is the same as `--dry-run` |
| `FORCE_LEVEL0` | `0` | `1` is the same as `--level0` |

## Restoring on the target

Each backup directory has a marker file, `.livesync_complete`. Compare them to
choose a slot:

```bash
head -v -n 20 /vbox/backup/oradb01.?/.livesync_complete
```

| Marker | Meaning |
|---|---|
| `state=complete` | Good up to `last_snapshot` |
| `state=updating` | An incremental is running or was interrupted. `last_snapshot` should still be restorable; if it fails, use the other slot |
| No marker | Incomplete; do not use |

Then register that slot and restore its `last_snapshot`, or any older snapshot
in the chain:

```bash
VBoxManage registervm /vbox/backup/oradb01.A/oradb01.vbox
VBoxManage snapshot oradb01 restore <last_snapshot>
VBoxManage discardstate oradb01    # optional: cold boot instead of resuming RAM
VBoxManage modifyvm oradb01 --cableconnected1 off    # see the warning below
VBoxManage startvm oradb01
```

> **Warning: disconnect the network cables before starting a copy as a test.**
> The copy has the same IP and MAC addresses as the original, and a resumed copy
> carries on with whatever the original was doing on the network.
>
> It is also needed for the copy to run at all if the network interface has a
> different name on the backup host. The VM then fails almost immediately, unless
> you disconnect the cable or choose an interface that exists there.

- Do this after restoring the snapshot, because a restore also brings back the
  original network settings. The next sync replaces them too, so repeat it each
  time.
- Repeat it for every network adapter: `--cableconnected2`, and so on. In the
  VirtualBox GUI, it is the "Cable Connected" box in each adapter's settings.
- To run the copy in place of the original, choose an interface on the backup host
  instead. `VBoxManage list bridgedifs` shows their names:

  ```bash
  VBoxManage modifyvm oradb01 --bridgeadapter1 <interface>
  ```

In full mode the directory is `/vbox/backup/oradb01`. If it has
`last_snapshot=none`, the VM was not running when copied; skip the
`snapshot restore` step.

### Backing up again after opening a copy

An opened copy can still take incrementals. Every run compares the whole VM
directory on both sides, so `rsync` repairs whatever changed on the target.

- **Power the VM off on the target first.** The script refuses to run while it is
  running there; otherwise it unregisters the VM and keeps the files. It can only
  check this if `TARGET_VBOX=1` and the SSH user is the one who registered the VM.
  If not, it could overwrite the disks of a running VM.
- **Changes made in the opened VM are lost** when that slot is next synced. To
  keep them, clone the VM to a directory outside `DEST_BASE`.
- Keep `RSYNC_DELETE=1`, so that files created on the target are removed.
- Deleting snapshots on the target changes the base disk. The next incremental
  must then read all of it, and can take much longer.

If you opened the most recent backup and want to leave its files alone for now,
use `--level0` for the next run. It overwrites the older slot, as long as the
newer one is `state=complete`. The VM must still be powered off on the target.

## Limitations

- Snapshots you took yourself count toward `MAX_DIFF_PCT`. If they are large,
  every run becomes a level 0; raise the limit or set it to `0`.
- Ctrl-C does not cancel a snapshot merge. The script waits for the merge in
  progress to finish before it exits, which can take a long time.
- Crash-consistent means the guest recovers as it would after a power loss.
  This does not replace application-level backups, such as RMAN for Oracle.

## If the VM is not running

The script backs up the VM as it was left, whether it is off, saved or paused, and
logs a warning. It does not start the VM. A copy of a saved VM resumes from the
moment it was saved, which can be long before the backup was made.

## If other VMs become unresponsive during a backup

`rsync` can fill the source host's network link. VMs bridged to the same
interface then appear to hang, although they are still running. To check, find the
interface used to reach the target and the ones the VMs are bridged to:

```bash
ip route get <target_ip>
VBoxManage list -l runningvms | grep -E '^Name:|Bridged'
```

If they are the same, watch that interface during the copy with `sar -n DEV 5`.
About 110000 `txkB/s` is a full 1 Gb/s link. There are two ways to fix it:

- Set `RSYNC_BWLIMIT`. `50M` uses a little under half of a 1 Gb/s link.
- Send the backup through a separate network interface. Give it and the target
  addresses in their own subnet, and set `DEST_HOST` to the target's new address.
  Connect once with `ssh` by hand to accept the host key.

  Make sure nothing else uses that subnet, including VMs bridged to the same
  network and VMs that are powered off. A duplicate IP address can let the backup
  start and then break it partway through with `Broken pipe` and `rsync` code 10.
  Before assigning each address, check it from the source host. Expect
  `Received 0 response(s)`:

  ```bash
  arping -D -I <interface> -c 3 <new_ip>
  ```

  If a backup fails this way, run `ip neigh show <source_ip>` on the target. The
  MAC address should be the source host's; one starting with `08:00:27` is
  usually a VirtualBox VM.

The VM being backed up also pauses while its RAM is saved, unless `SNAP_LIVE=1`.
That is expected.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success |
| `1` | Error, such as a failed snapshot or transfer |
| `2` | Configuration or precheck error |
| `3` | Cleanup or merge failed, or the VM is in the wrong state; manual action needed, see the log |
| `4` | An auxiliary script failed (`--aux-strict` only) |
| `130` | Interrupted by a signal |

If a run fails, the script tries to remove the snapshots that run created. To see
what is on the VM:

```bash
VBoxManage snapshot oradb01 list
```

## License

[MIT](LICENSE)
