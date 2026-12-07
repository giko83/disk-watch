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
- No timer runs `check` yet: run it yourself, or from cron, until scheduling ([#20](https://github.com/giko83/disk-watch/issues/20)) lands.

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

`event` is `started`, `start_failed`, or a state written by `check` (`running`, `completed`, `failed`, `aborted`, `unavailable`). For `started`, `detail` holds `baseline=` (checksum of the newest drive log entry at start) and the drive's duration estimate `expected_minutes=N`; for results it holds the drive's log line or the reason. Rows are only appended.

## Not supported

- Conveyance, selective, offline-immediate and vendor tests, and anything that writes (`badblocks -w` and similar). There is no option to request them.
- NVMe drives do not report a duration estimate through `smartctl -c`; the preview says so. NVMe self-tests need smartmontools 7.3 or later.
