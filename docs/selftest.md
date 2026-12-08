# SMART self-tests on demand

Disk Watch can ask a drive to run its own firmware self-test. Only the two non-destructive kinds exist here: **short** (usually a few minutes) and **long** (a full surface read, often hours on large HDDs). Nothing writes to the disk, and nothing runs unless you ask.

## Run one

```sh
# 1. Preview: identifies the drive, checks support, shows duration and wake risk. Starts nothing.
sudo /usr/local/sbin/disk-watch.sh smart-test start --device /dev/disk/by-id/ata-WDC_... --type short --wake-ok
# 2. Start it.
sudo /usr/local/sbin/disk-watch.sh smart-test start --device /dev/disk/by-id/ata-WDC_... --type short --wake-ok --yes
# 3. Later: read the result from the drive and record it.
sudo /usr/local/sbin/disk-watch.sh smart-test check
# Any time, without touching a disk:
/usr/local/sbin/disk-watch.sh smart-test status
```

- `--wake-ok` is always required: the check and the test itself spin up a sleeping disk, and it stays awake for the whole test.
- Without `--yes` the command only shows the preview. With `--yes` it runs exactly `smartctl -t short|long -- DEVICE`.
- Needs `smartmontools` and root (or permission on the device). Nothing else in Disk Watch needs `smartctl`.
- During a long test the drive answers I/O more slowly. A USB disk must stay connected until the end; unplugging or a host reboot aborts the test.

## Status and results

| State | Meaning |
| --- | --- |
| `pending` | Started; no check has read the drive since. |
| `running` | The drive reports the test in progress (with % remaining when available). |
| `completed` | The drive logged "Completed without error". |
| `failed` | The drive logged a failure (read, electrical, servo, unknown, fatal). |
| `aborted` | Aborted by host or reset, or the drive is neither testing nor logged a new result (reset, power loss, USB unplug). |
| `unavailable` | The disk could not be read, has wake policy `never-wake`, or its path now shows a different disk. The test stays open and the next check tries again. |
| `start_failed` | smartctl refused to start the test. |

- `smart-test status [--device ID|PATH]` reads only `<state>/selftest/log.tsv`. It never runs smartctl.
- `smart-test check [--device ID|PATH]` looks only at tests that are still open (`pending`, `running`, `unavailable`). It calls `smartctl -n standby -i -c -l selftest`, so **a disk in standby is skipped and never woken**. A drive still testing is awake anyway. USB bridges that ignore standby checks should have `WAKE_POLICY[...]=never-wake`; such disks are not contacted.
- The result is matched to the disk by serial/WWN. If the recorded path now shows another disk, nothing is attributed to the test.
- At start, Disk Watch remembers the newest entry of the drive's self-test log. `check` accepts only an entry that appeared after that, so an old result is never reported as the new one.
- Only state changes are written to the log. Failed and aborted tests send a notification through the configured transport. `SELFTEST_NOTIFY=all` also reports completed tests; `off` sends nothing (see [configuration](configuration.md)).
- `disk-watch-selftest.timer` runs `check` every hour (through `run-scheduled`, below). With no open test it only reads the log file.

## Scheduled self-tests

Off by default. To enable them for one disk, set both lines in `/etc/disk-watch.conf`:

```sh
WAKE_POLICY["/dev/disk/by-id/ata-WDC_WD40EFRX_WD-WCC7K0000001"]=allow-scheduled
SELFTEST_SCHEDULE["/dev/disk/by-id/ata-WDC_WD40EFRX_WD-WCC7K0000001"]="short:7 long:30"
# SELFTEST_HOURS=2-6   # local hours in which a test may start (default)
```

`disk-watch-selftest.timer` (installed and enabled by `install.sh`) runs `disk-watch.sh smart-test run-scheduled` every hour:

1. `check` for open tests, as above.
2. Scheduled SMART readings (`SMART_READINGS`, see [quality](quality.md)) that are due, then `alerts` if any was saved.
3. For each disk in `SELFTEST_SCHEDULE`, inside `SELFTEST_HOURS` only: if no test on it is still open and one is due, it starts **one** test with `smart-test start --scheduled`. A long test is preferred when due and counts as a short one too.

Safety rules:

- A disk without `allow-scheduled` is refused before smartctl runs, so `never-wake` and the default `allow-wake-on-demand` disks are never tested by the timer.
- A path that does not exist (USB disk unplugged) is skipped without contacting anything.
- If the checks refuse a disk after contacting it (no self-test support, no stable ID, test already running), the refusal is logged and the disk is retried after one day, not every hour.
- Only one `smart-test` command runs at a time on a host, and only one test per disk is ever open.

Impact: a short test usually takes 1-2 minutes. A long test reads the whole surface, which takes hours on large HDDs (the drive's estimate is shown by the preview), keeps the disk spinning and slows its I/O. Pick hours when the disk is idle. Cron instead of systemd: run `disk-watch.sh smart-test run-scheduled` hourly; the command needs no daemon.

## When a test is refused

Every refusal happens before any test starts.

| Message | Reason |
| --- | --- |
| `wake policy is never-wake; no smartctl was run` | The disk has `WAKE_POLICY[...]=never-wake` (see [configuration](configuration.md)). The disk is not contacted at all. |
| `Wake policy cannot be evaluated` | The config is missing (when named explicitly), cannot be sourced or has an invalid policy value. Fails safe. |
| `no reliable serial or WWN` | Without a stable ID the result could not be tied to this disk after a reboot. |
| `interface not recognised as ATA/SATA or NVMe` | SCSI disks and USB bridges without SAT pass-through cannot be checked safely, so they are refused. |
| `does not report ... self-test support` | The drive does not advertise self-tests. |
| `SMART is disabled on the drive` | Enable it first with `smartctl -s on DEVICE` if you want to. |
| `a self-test is already in progress` | Starting another would abort the running one. |
| `Another self-test command is running` | Only one `smart-test` command runs at a time on a host. |

## Log

Each start (or failed start) appends a row to `<state>/selftest/log.tsv` (private, mode 600):

```
timestamp_utc  device  id  model  type  event  detail
```

Export and retention:

```sh
disk-watch.sh smart-test history [--device ID|PATH] --format tsv|csv|jsonl   # read-only
sudo disk-watch.sh smart-test prune --retain-per-disk 50                       # explicit, deletes older rows
```

- `history` never contacts a disk. CSV cells starting with `= + - @` are prefixed with `'` so spreadsheets do not run them.
- `prune` keeps the newest N rows per disk ID and always keeps every row from a disk's last start on, so an open test is never lost. It rewrites the file atomically under the self-test lock. Nothing is pruned automatically; at a few rows per test the log stays small for years.
- Backup and restore: see [operations](operations.md#back-up-and-restore-the-disk-history).

`event` is `started`, `start_failed`, or a state written by `check` (`running`, `completed`, `failed`, `aborted`, `unavailable`). For `started`, `detail` holds `baseline=` (checksum of the newest drive log entry at start) and the drive's duration estimate `expected_minutes=N`; for results it holds the drive's log line or the reason. Rows are only appended.

## Not supported

- Conveyance, selective, offline-immediate and vendor tests, and anything that writes (`badblocks -w` and similar). There is no option to request them.
- NVMe drives do not report a duration estimate through `smartctl -c`; the preview says so. NVMe self-tests need smartmontools 7.3 or later.
