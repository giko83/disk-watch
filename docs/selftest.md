# SMART self-tests on demand

Disk Watch can ask a drive to run its own firmware self-test. Only the two non-destructive kinds exist here: **short** (usually a few minutes) and **long** (a full surface read, often hours on large HDDs). Nothing writes to the disk, and nothing runs unless you ask.

## Run one

```sh
# 1. Preview: identifies the drive, checks support, shows duration and wake risk. Starts nothing.
sudo /usr/local/sbin/disk-watch.sh smart-test start --device /dev/disk/by-id/ata-WDC_... --type short --wake-ok
# 2. Start it.
sudo /usr/local/sbin/disk-watch.sh smart-test start --device /dev/disk/by-id/ata-WDC_... --type short --wake-ok --yes
# 3. Read the result when the drive says it is done.
sudo smartctl -l selftest /dev/disk/by-id/ata-WDC_...
```

- `--wake-ok` is always required: the check and the test itself spin up a sleeping disk, and it stays awake for the whole test.
- Without `--yes` the command only shows the preview. With `--yes` it runs exactly `smartctl -t short|long -- DEVICE`.
- Needs `smartmontools` and root (or permission on the device). Nothing else in Disk Watch needs `smartctl`.
- During a long test the drive answers I/O more slowly. A USB disk must stay connected until the end; unplugging or a host reboot aborts the test.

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

`event` is `started` or `start_failed`; `detail` holds the drive's duration estimate (`expected_minutes=N`) or the smartctl exit mask. The row records that a test was **started**, not its outcome: tracking progress and results is [#25](https://github.com/giko83/disk-watch/issues/25), schedules are [#20](https://github.com/giko83/disk-watch/issues/20).

## Not supported

- Conveyance, selective, offline-immediate and vendor tests, and anything that writes (`badblocks -w` and similar). There is no option to request them.
- NVMe drives do not report a duration estimate through `smartctl -c`; the preview says so. NVMe self-tests need smartmontools 7.3 or later.
