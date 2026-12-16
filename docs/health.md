# SMART readings, reports and exports

Disk Watch can keep a history of SMART readings. **Reading the history never touches a disk.** Only one command talks to hardware, and only when you ask for it explicitly with `--refresh --wake-ok`.

## Take a reading

```sh
sudo /usr/local/sbin/disk-watch.sh health --device /dev/nvme0 --refresh --wake-ok
```

- Runs `smartctl -a` once on that device (needs `smartmontools`) and appends one row to `<state>/health/snapshots.tsv`.
- **May spin up a sleeping disk.** Do not run it on USB backup disks meant to stay asleep unless you accept that. See [smart-usb-standby](smart-usb-standby.md).
- Does not start self-tests, write to the disk, schedule anything or change smartd.
- Prefer a `/dev/disk/by-id/...` path when one exists.
- Optional `--retain-per-disk N` (1 to 999999) keeps only the newest N rows per disk after saving. **Older rows are deleted**; back up the file first. Without it the history only grows.

Readings are automatic only for disks you list in `SMART_READINGS` with wake policy `allow-scheduled`; those use `smartctl -n standby` and skip a sleeping disk. See [quality](quality.md). Each reading also appends degradation counters to `health/counters.tsv`, and `--retain-per-disk` applies to both files.

### When a reading is refused

| Message | Reason |
| --- | --- |
| `SMART acquisition failed (smartctl exit mask N ...)` | smartctl reported a command, open or SMART-command error (exit bits 0-2). Partial output is not saved. Bits 3-7 (health findings, error logs) do not block saving. |
| `No readable SMART report` | The output contains no recognizable SMART section. |
| `Incompatible SMART snapshot header` / `Malformed SMART snapshot rows` | The existing history is damaged or from an unknown format. Checked **before** smartctl, so the disk is not woken. Inspect the file; nothing is changed. |
| `Unsafe SMART snapshot storage path` | The state directory, history or lock is a symlink, a hard link or not a regular file. Use a real private directory. |
| `SMART identity warning: no reliable serial/WWN` | Saved, but the disk ID is the device path, which can change after a reboot. |

## Disk identity

Each row has an `id` used to group readings of the same disk:

1. the firmware serial number, if it is real (placeholders such as `UNKNOWN`, `N/A`, `To Be Filled By O.E.M.`, all zeros or all `F` are ignored);
2. otherwise a valid 16-hex-digit WWN, saved as `wwn:<hex>`;
3. otherwise the device path you passed, with the warning above.

This is text parsing of the smartctl report, not discovery through `/dev/disk/by-id` or a check of USB bridge capabilities.

## Read the history

```sh
disk-watch.sh status                              # cursor, number of readings, active alerts
disk-watch.sh disks                               # last reading per disk (health is the same without --refresh)
disk-watch.sh health --device WD-ABC123           # last reading for one disk, by id or path
disk-watch.sh history --device WD-ABC123          # every reading for one disk
disk-watch.sh report --since 2026-10-01           # every reading since a date
```

All accept `--state-dir DIR` and `--format`. Missing values are printed as `unavailable`, never as zero. `health=passed` is only the firmware's overall verdict, not a reliability guarantee: look at pending and reallocated sectors and media errors too.

## Fields

| Column | Meaning |
| --- | --- |
| `timestamp_utc` | When the reading was taken |
| `device`, `id`, `model` | Path used, disk identity (see above), model name |
| `health` | `passed`, `failed` or `unavailable` |
| `temperature_c`, `power_on_hours` | As reported |
| `reallocated`, `pending` | ATA `Reallocated_Sector_Ct`, `Current_Pending_Sector` |
| `media_errors` | NVMe `Media and Data Integrity Errors` |
| `gb_written` | Approximate decimal GB written |
| `wear_percent` | NVMe `Percentage Used`, or 100 minus ATA `Percent_Lifetime_Remain` |
| `last_test` | `in_progress`, `completed_ok`, `failed_or_interrupted` or `unavailable` (coarse, from the self-test log) |

`--format metrics-tsv` adds raw counters and provenance:

| Column | Meaning |
| --- | --- |
| `interface` | `nvme`, `sata`, `ata`, `scsi` or `unavailable` |
| `write_counter`, `write_raw`, `bytes_per_unit` | Counter used for writes and its scale: NVMe data units (512,000 bytes), ATA `Host_Writes_32MiB` (33,554,432), ATA `Total_LBAs_Written` (logical sector size) |
| `wear_counter`, `wear_raw` | NVMe `Percentage Used` (can exceed 100) or ATA `Percent_Lifetime_Remain` |
| `erase_counter`, `erase_raw` | ATA average block-erase count, when exposed |
| `write_bytes` | Exact bytes written, computed without floating point |
| `write_provenance`, `wear_provenance`, `erase_provenance` | `reported`, `derived` or `unavailable` |
| `write_delta_bytes` | Bytes written since the previous comparable reading of the same disk; `unavailable` after a counter reset, a model or scale change, or for path-based IDs |

`--format tsv` keeps the original 13 columns for compatibility. History written by older versions (13 columns) is migrated to the 21-column storage format on the next refresh, with new fields set to `unavailable`.

## Export

Read-only, to stdout, never with `--refresh`:

```sh
disk-watch.sh disks --format csv > disks.csv
disk-watch.sh history --device WD-ABC123 --format jsonl > history.jsonl
disk-watch.sh health --format prometheus > /var/lib/node_exporter/textfile/disk_watch.prom.tmp \
  && mv /var/lib/node_exporter/textfile/disk_watch.prom.tmp /var/lib/node_exporter/textfile/disk_watch.prom
```

- **CSV**: header row plus the 26 `metrics-tsv` columns. Missing data is `unavailable`. Text starting with `=`, `+`, `-` or `@` is prefixed with `'` so spreadsheets do not run it as a formula.
- **JSONL**: one object per line; missing data is `null`; counters longer than 15 digits are strings to avoid precision loss.
- **Prometheus textfile** (`disks` and `health` only): gauges `disk_watch_smart_snapshot_timestamp_seconds`, `disk_watch_smart_health_passed`, `..._temperature_celsius`, `..._power_on_hours`, `..._reallocated_sectors`, `..._pending_sectors`, `..._media_errors`, `..._wear_percent`, `..._written_bytes`, labelled `id`, `device`, `model`. Missing values are omitted. Values are the last saved reading, not live: alert on the timestamp metric if readings get old.

Exports contain serial numbers and models. Treat them as private.

## Privacy and storage

The history is a TSV file with mode `600` in a `700` directory. It contains serials and models, no tokens. Back it up if it matters to you; the installer and updater never touch it.
