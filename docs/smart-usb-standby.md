# SMART monitoring without waking sleeping USB disks

Disk Watch reads the **kernel journal** for I/O errors. That journal scan does not query SMART or spin up a monitored data disk by itself. SMART checks are a separate feature provided by `smartd`, which can wake sleeping disks on some USB-SATA bridges.

## Why `-n standby` is not always enough

The `-n standby` option tells `smartd` to skip a check when it can determine that a drive is in standby. Some USB-SATA bridges do **not** support ATA CHECK POWER STATUS, so `smartd` cannot make that determination and may ignore the directive.

A characteristic journal entry is:

```text
Device: /dev/sdX [SAT], no ATA CHECK POWER STATUS support, ignoring -n Directive
```

**If this appears, do not assume that periodic SMART polling will preserve standby.**

## Diagnose without querying the sleeping drive

These commands inspect configuration, device symlinks, or existing logs; they do not issue SMART commands to the sleeping disk:

```sh
sudo journalctl -u smartmontools -b --no-pager | grep -Ei 'CHECK POWER|standby|ignoring -n|monitoring|opened'
sudo grep -Ev '^([[:space:]]*#|[[:space:]]*$)' /etc/smartd.conf
ls -l /dev/disk/by-id/          # or: disk-watch.sh devices (bus, preferred path, wake policy)
```

Do **not** run `smartctl -a`, `smartctl -x`, or `smartd -q onecheck` merely to verify that a drive remains asleep: these operations may wake it. A reported standby state from an unreliable USB bridge is not proof that the platters are stopped.

## Configure only disks that should be polled

When a bridge cannot reliably report the drive's power mode, the conservative solution is to **exclude that disk from periodic SMART checks**, while retaining kernel I/O error monitoring through Disk Watch.

1. Identify the drives that *should* receive SMART polling by their persistent `/dev/disk/by-id/` symlinks.
2. Back up `/etc/smartd.conf`.
3. Replace `DEVICESCAN` with explicit entries for only those drives.
4. Restart `smartmontools` and confirm the monitored-device count and names in the daemon logs.

Illustrative configuration (replace the identifier with a real one; confirm that `-d sat` is appropriate for your device):

```text
/dev/disk/by-id/ata-EXAMPLE_DRIVE_SERIAL -d sat -a -n standby -m root -M exec /usr/local/sbin/disk-watch-smart.sh
```

The `-n standby` option still depends on power-status support **for each included drive**. If an included drive reports `ignoring -n Directive`, it may still be awakened by polling.

After restarting, read the **new** log entries:

```sh
sudo systemctl restart smartmontools
sudo journalctl -u smartmontools -n 50 --no-pager
```

Look for the list of devices and `Monitoring N ATA/SATA ... devices`. Historical lines from the previous daemon instance may still mention excluded drives; compare timestamps or the new `smartd` process ID.

## What protection remains?

- Disk Watch still scans the kernel journal for I/O and storage errors **when they occur**.
- Excluded drives no longer receive automatic SMART checks from `smartd`, so **SMART-only warnings, attribute changes, and temperature alerts are no longer available for those drives**.
- Other services, mounts, backups, or filesystem access can still wake a sleeping disk. Exclusion from `smartd` is not a guarantee of permanent standby.
- A failing disk should not be kept in service solely to preserve standby. Keep verified backups and plan replacement.

This procedure intentionally avoids a disk-specific sleep timer: USB enclosure firmware, mount behavior, and power management differ between systems.

## Wake policy per disk (#28)

Disk Watch itself reads SMART only on an explicit `health --device /dev/X --refresh --wake-ok`. You can additionally declare, per disk, that it must never do so:

```sh
# /etc/disk-watch.conf
WAKE_POLICY["/dev/disk/by-id/usb-EXAMPLE_BACKUP_DISK"]=never-wake   # e.g. the USB-SATA Restic disk
```

| Policy | Explicit `--refresh --wake-ok` | `--refresh --scheduled` (schedulers) |
| --- | --- | --- |
| `never-wake` | refused (exit 3) | refused |
| `allow-wake-on-demand` (default) | allowed | refused |
| `allow-scheduled` | allowed | allowed |

A refusal happens **before** `smartctl` runs. If several entries match one disk (path, alias or saved ID) the strictest wins. If the config cannot be evaluated or contains an invalid value, the refresh is refused. Use the persistent by-id path as key: a saved-ID key only works after a snapshot for that path exists. Cached reports (`health`, `history`, `report`, `alerts`) are never affected.

Diagnose without contacting any disk (reads only the existing smartd log):

```sh
disk-watch.sh policy --device /dev/disk/by-id/usb-EXAMPLE_BACKUP_DISK
disk-watch.sh policy --diagnose
```

`--diagnose` lists devices for which smartd logged `no ATA CHECK POWER STATUS support`; for these `smartctl -n standby` is **not** treated as safe, and a `never-wake` entry is recommended. The absence of that message is not proof of safe standby.

Limits: verified with mocked `smartctl`/`journalctl` only (`bash tests/test-wake-policy.sh`), not with a real USB bridge. The policy only governs Disk Watch; `smartd`, mounts, backups and other software can still wake a disk. No `hdparm` is required.
