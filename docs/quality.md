# Disk quality: counter trends and risk score

`disk-watch.sh quality` turns the saved SMART readings into one report per disk: the counters that indicate wear or damage, how much they changed in the last 7, 30 and 90 days, usage, and a 0-100 data-loss risk score with the items that make it up. **It reads saved history only and never contacts a disk.**

```sh
disk-watch.sh quality                         # every disk
disk-watch.sh quality --device WD-WCC7K0000001
disk-watch.sh quality --format tsv            # or jsonl, one row/object per disk
```

The score is a **heuristic**, not a prediction. A disk with a low score can still fail without warning, and many drives die without any counter moving first. Keep backups either way.

## Getting regular readings

A trend needs readings over time. Configure them per disk in `/etc/disk-watch.conf` (off by default):

```sh
WAKE_POLICY["/dev/disk/by-id/ata-WDC_WD40EFRX_WD-WCC7K0000001"]=allow-scheduled
SMART_READINGS["/dev/disk/by-id/ata-WDC_WD40EFRX_WD-WCC7K0000001"]=24   # hours between readings
```

The hourly `disk-watch-selftest.timer` takes a reading when one is due:

- only for disks with `allow-scheduled`, only for persistent `/dev/disk/by-id` paths (kernel names like `/dev/sda` are refused), and only if the path exists;
- with `smartctl -n standby`: **a disk in standby is not woken**; the reading is retried the next hour. USB bridges that ignore this check (see [devices](devices.md)) must stay `never-wake` and are never read;
- after at least one successful reading it runs `alerts`, so threshold alerts no longer need your own cron.

Each reading appends a row to `health/snapshots.tsv` (as before) and to `health/counters.tsv` (new). Readings taken by hand with `health --refresh --wake-ok` count too.

## Counters

| Column | Source | Meaning |
| --- | --- | --- |
| `reallocated` | ATA 5 | Sectors the drive replaced with spares |
| `reported_uncorrect` | ATA 187 | Errors the drive could not correct |
| `command_timeout` | ATA 188 | Aborted commands (only when the raw value is a plain number; some vendors pack three values) |
| `pending` | ATA 197 | Unreadable sectors waiting to be reallocated |
| `offline_uncorrectable` | ATA 198 | Sectors found unreadable by the offline scan |
| `udma_crc_errors` | ATA 199 | Transfer errors: almost always the cable, port or USB bridge, not the platters |
| `media_errors` | NVMe | Media and data integrity errors |
| `available_spare`, `spare_threshold` | NVMe | Remaining spare blocks and the vendor's threshold, in % |
| `critical_warning` | NVMe | Critical warning bit field (0 = none) |
| `wear_percent` | NVMe percentage used, ATA percent lifetime remaining | Endurance used |
| `power_on_hours`, `power_cycles`, `written_gb` | both | Usage |

A value the drive does not report stays `unavailable`. It never raises or lowers the score.

Readings saved before this version exist only in `snapshots.tsv`; `quality` uses them for the counters they have (reallocated, pending, media errors, wear, hours, written).

## Changes over time

For each window (7, 30, 90 days) the change is the latest value minus the newest reading at or before the start of the window.

- `+N~`: there is no reading that old yet, so the change is measured from the oldest reading inside the window.
- `reset`: the counter went down (firmware reset, a different bridge reporting other values, or a replaced disk with the same ID). It never counts as growth.
- `STALE` after the dates: the last reading is more than 7 days old.

## Score

Points add up to at most 100. Each item has a cap, so one noisy counter cannot dominate.

| Item | Points (default weight) | Cap |
| --- | --- | --- |
| Firmware health FAILED | 100 | 100 |
| Pending sectors | 10 per sector (`QUALITY_WEIGHT_PENDING`) | 40 |
| Offline uncorrectable | 10 per sector (`OFFLINE_UNCORRECTABLE`) | 40 |
| Reported uncorrectable | 5 per error (`REPORTED_UNCORRECT`) | 30 |
| NVMe media errors | 10 per error (`MEDIA_ERRORS`) | 40 |
| Reallocated sectors | 1 per sector (`REALLOCATED`) | 20 |
| Reallocated growth in 30 days | 5 per sector (`REALLOCATED_GROWTH`) | 30 |
| Command timeout growth in 30 days | 1 each (`COMMAND_TIMEOUT_GROWTH`) | 10 |
| CRC error growth in 30 days | 1 each (`UDMA_CRC_GROWTH`), labelled cable/bridge | 10 |
| NVMe critical warning set | 50 (`CRITICAL_WARNING`) | 50 |
| NVMe spare at or below threshold | 50 (`SPARE_BELOW_THRESHOLD`) | 50 |
| Wear 80% or more | 2 per point above 79 (`WEAR`) | 40 |

Rating: 0 minimal, 1-19 low, 20-49 elevated, 50-79 high, 80-100 critical.

Change a weight with `QUALITY_WEIGHT_<ITEM>=N` (0 to 100; 0 turns the item off) in `/etc/disk-watch.conf`. Unknown names are rejected. The weights are a judgment call: pending and uncorrectable sectors weigh most because they mean data could not be read; reallocations that keep growing weigh more than a stable old count; CRC errors weigh little because they point to the connection.

## Alerts over a window

By default `alerts` compares growth rules (reallocated, media errors) with the first reading ever. With `ALERT_GROWTH_WINDOW_DAYS=30` it compares with the newest reading at or before 30 days ago instead, so an old, stable count stops alerting and recent growth stands out. See [alerts](alerts.md).
