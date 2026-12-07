# Disks, persistent paths and capabilities

`/dev/sda` can become `/dev/sdb` after a reboot or when a USB disk is plugged in a different order. Every per-disk setting (`WAKE_POLICY`, `SELFTEST_SCHEDULE`) should therefore use a `/dev/disk/by-id/...` path, which udev derives from the model and serial.

## List disks (contacts no disk)

```sh
/usr/local/sbin/disk-watch.sh devices            # readable list
/usr/local/sbin/disk-watch.sh devices --format tsv
```

For each disk in `/sys/block` (loop, RAM and partition devices are skipped) it shows:

- the persistent path to use in the config. The preferred link is the model/serial one (`ata-`, `nvme-`, `usb-`, `scsi-S`), then `wwn-` or `nvme-eui.`. Partitions are ignored.
- the bus (`sata`, `usb`, `nvme`, `virtio`, `mmc`, `unknown`) from the sysfs device path, and HDD/SSD from `queue/rotational`.
- the effective wake policy.
- what the bus allows, **without asking the disk**. USB disks are always shown as "unknown" for the standby check, because many USB-SATA bridges ignore it.

Only sysfs files and udev symlinks are read. No `smartctl`, no I/O to the disk.

## Probe one disk's SMART features (explicit)

```sh
sudo /usr/local/sbin/disk-watch.sh devices --probe --device /dev/disk/by-id/usb-... --wake-ok
```

- Runs `smartctl -n standby -i -c` once. A disk that answers "in standby" is not woken and the probe stops there.
- `--wake-ok` is required, because a bridge that ignores the standby check spins the disk up anyway. `never-wake` disks are refused before smartctl runs.
- Reports model, serial, WWN, SMART availability, self-test support and the power-state check.

The power-state check is interpreted fail-safe:

| smartctl says | Reported as |
| --- | --- |
| `Device is in STANDBY/SLEEP` | supported; disk left asleep |
| `Power mode is: ACTIVE or IDLE` | supported. Behind a USB bridge this is still not proof that SMART reads leave the disk asleep. |
| `CHECK POWER MODE not implemented, ignoring -n option` | **UNSUPPORTED**: any SMART read can spin it up. Advice: `never-wake`. |
| nothing about power mode | unknown, treated as unsupported |
| open/identify failure | SMART unavailable. Disk Watch does not guess `-d sat` or other device types. |

The smartd log equivalent (`no ATA CHECK POWER STATUS support`) is read by `disk-watch.sh policy --diagnose` without contacting any disk; see [smart-usb-standby](smart-usb-standby.md).

## Kernel names are refused or flagged

- `SELFTEST_SCHEDULE` keys like `/dev/sda` or `/dev/nvme0n1` are refused: a scheduled test must never land on another disk after a reboot.
- `WAKE_POLICY` keys like `/dev/sda` still work (removing protection would be worse), but `disk-watch.sh policy` prints a warning with the fix.
- Health snapshots and self-test results are keyed by the drive's serial or WWN, never by the `/dev` path, unless the drive reports neither (then a warning is printed, and self-tests are refused).
