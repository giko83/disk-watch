# Cached disk health and inventory

**Path fallback warning (#23 partial):** When no reliable serial or WWN is available, an explicitly authorized refresh warns on stderr that the saved device-path ID may change across reboots. This does not provide USB/SAT capability detection or historical ID migration.

Disk Watch now has **read-only, non-waking** health reports. No database, Python, web UI, daemon, or mandatory `smartctl` is needed to *read saved data*.

## Commands

After installation:

```sh
sudo /usr/local/sbin/disk-watch.sh status
sudo /usr/local/sbin/disk-watch.sh disks
sudo /usr/local/sbin/disk-watch.sh health
sudo /usr/local/sbin/disk-watch.sh history --device MY-DISK-SERIAL
sudo /usr/local/sbin/disk-watch.sh report --since 2026-10-01
sudo /usr/local/sbin/disk-watch.sh disks --format tsv
```

The `health` command without refresh is simply the last saved SMART snapshot per disk, **not a live scan**. You can limit it with `health --device SERIAL` (or the saved device path) without probing the drive. On a new installation it honestly reports `SMART history: unavailable` until at least one opt-in snapshot exists. `status --format tsv` exports key/value rows; the other TSV commands export a 13-column snapshot schema. For offline tests or portable mode, provide `--state-dir DIR` *after* the subcommand, or use `DISK_WATCH_STATE_DIR`.

## Explicitly collect a SMART health snapshot

**SMART access may wake a sleeping disk, and some USB-SATA adapters cannot report standby reliably.** Only run the following for a disk you intentionally want to query:

```sh
sudo /usr/local/sbin/disk-watch.sh health --device /dev/nvme0 --refresh --wake-ok
```

Replace `/dev/nvme0` with the exact device you have identified. Prefer a persistent `/dev/disk/by-id/...` path for SATA drives when available. The command runs `smartctl -a` once, then appends a limited, parsed snapshot to `/var/lib/disk-watch/health/snapshots.tsv`. It does **not** initiate short/long self-tests, perform writes to the device, configure schedules or change `smartd`.

`--refresh` and `--wake-ok` are both required. Do **not** run against USB backup disks deliberately configured to remain asleep (such as a Restic backup disk) unless you intentionally accept a spin-up. **Default reports never query hardware**, even if a `--device` filter is present.

## SMART acquisition failures (partial #21)

`smartctl -a` returns an **eight-bit status mask**, not a Boolean. On an explicitly authorized `health --device /dev/DEVICE --refresh --wake-ok`, Disk Watch now refuses to append a snapshot when any of bits 0–2 is set: invalid command line (1), device open/identify failure (2), or SMART command failure (4). A USB bridge may print a plausible model/health header and still report an access error; that partial output is **not** saved as trustworthy history. The command returns nonzero and reports the numeric mask without echoing the raw device output. Example: `SMART acquisition failed (smartctl exit mask 2; command/device/SMART access error); snapshot not saved`.

Bits 3–7 (8, 16, 32, 64, 128) indicate SMART health findings or error/self-test logs; they are **not** by themselves a reason to discard a readable report. For example, a report with exit mask 8 can still produce a saved snapshot with the reported health fields. A rejected acquisition does not run retention or modify existing snapshot history; cached commands never call `smartctl`. This is conservative: some USB bridges may produce partial useful data with bit 2 set, but such data is intentionally not recorded as a valid snapshot. No extra hardware probe, dependency, schema migration or automatic polling is introduced. Offline regression: `bash tests/test-health.sh`, with synthetic reports returning masks 1, 2, 4, 8 and 128. **Remaining:** acquisition failures and raw reports are not persisted as separate timestamped events; real USB/SAT/Proxmox validation is outstanding.

## Optional retention on explicit refresh (#21 partial)

The default history is **append-only**. To keep only the latest 100 rows **per saved disk ID**, explicitly opt in on a single authorized refresh:

```sh
sudo /usr/local/sbin/disk-watch.sh health --device /dev/nvme0 --refresh --wake-ok --retain-per-disk 100
```

The limit is an integer from 1 to 999999 (no leading zeros). The new sample is included, and the newest N rows for **each** saved ID are retained in original append order, even for other disks. This does not infer chronological order from timestamps, merge old path-based IDs with serial/WWN IDs, or validate that an ID is globally unique. **Older rows are deleted**: first make a private backup of `/var/lib/disk-watch/health/snapshots.tsv` and verify it can be read. Do not use retention when complete forensic history is required. There is no automatic schedule, config default or background pruning.

After the SMART probe, the command holds the existing snapshot lock, revalidates history, stages the candidate and filtered file privately in the same health directory, then replaces `snapshots.tsv` by one filesystem rename. An awk/copy/write failure leaves the previous file unchanged and cleans temporary files best-effort; a sudden crash may leave temporary files to inspect. The existing state directory must be trusted: this is not race-proof against hostile concurrent writers, and no automatic backup or restore is provided. GNU `mktemp`, `mv`, `stat`, `flock`, `awk` and core utilities are required only for explicit live refresh/retention; cached reports do not change. Offline tests: `bash tests/test-health.sh` (mocked smartctl, no root, disks or network).

## Existing history format guard

Before any explicit SMART probe, refresh rejects snapshot and lock targets that are symlinks (including dangling symlinks), non-regular files or regular files with multiple hard links. This prevents writing to another path sharing the same inode (for example a hardlinked unrelated file). The check runs again before append and under the lock; it is **best-effort, not race-proof**. Use a private, trusted state directory. A hardlinked existing history or lock must be investigated and separated manually; no automatic migration is performed. This check requires GNU `stat` (coreutils) **only for opt-in refresh**, not for cached `status`/`health`/`history` reads. Offline regression: `bash tests/test-health.sh` (no real SMART devices).

An explicit `health --refresh --wake-ok` refuses to append if the existing nonempty `health/snapshots.tsv` has a header other than the supported 13-column legacy or 21-column extended schema, or if that header lacks its terminating newline. It also rejects existing data rows with a field count that differs from its header, missing timestamp/device/ID, a malformed UTC timestamp (including invalid Gregorian dates or times), unknown `health`/`last_test` status values, malformed numeric metrics, or a final line without a newline (which would otherwise be joined to the next appended record). Numeric counters must be unsigned integers or `unavailable`; `gb_written` also accepts a nonnegative decimal such as `1.02`. Negative, empty, scientific-notation and nonnumeric metric values are rejected. NVMe wear percentages above 100 remain valid. These checks happen **before smartctl**, so rejected history does not wake the disk; they repeat under the snapshot lock. The existing file is left unchanged, and cached read commands are unaffected. Validation scans the existing history on each explicit refresh; it does not validate metric semantics or leap-second authenticity, repair damaged data or protect against concurrent hostile filesystem changes.

To diagnose the mismatch without changing the file, inspect the first line, for example:

```sh
sudo head -n 1 /var/lib/disk-watch/health/snapshots.tsv
sudo awk -F '\t' 'NR==1 {width=NF} NR>1 && (NF!=width || $1=="" || $2=="" || $3=="") {print "invalid row:", NR}' /var/lib/disk-watch/health/snapshots.tsv
sudo awk -F '\t' 'NR>1 && $1 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/ {print "invalid UTC shape:", NR}' /var/lib/disk-watch/health/snapshots.tsv
```

Preserve the original history and investigate the schema or damaged rows before attempting any manual conversion. The examples detect column-count/required-field problems and timestamp shape, but not invalid calendar days or clock ranges; refresh performs those additional checks. An unterminated final row must be checked separately. Refresh uses existing Bash, `awk` and GNU coreutils (`tail`); no new runtime service or hardware probe is required. The first successful explicit refresh migrates valid legacy history under the snapshot lock by atomic rename. All original columns are preserved and new fields for older samples are set to `unavailable`. Cached reads do not migrate data.

## Snapshot fields

`timestamp_utc`, `device`, `id` (SMART serial if available, otherwise validated WWN prefixed `wwn:`, otherwise device path), `model`, `health` (firmware SMART overall result), `temperature_c`, `power_on_hours`, `reallocated`, `pending`, `media_errors`, `gb_written`, `wear_percent`, `last_test`.

Unavailable information is printed literally as `unavailable`, **never as zero**. `gb_written` is an approximate decimal-GB display rounded to two places. Extended output includes exact integer byte conversion when supported. `last_test` is a coarse indicator from the available SMART text, not a complete timestamped self-test log. `health=passed` only reflects the SMART firmware overall assessment and **does not certify disk reliability**; check pending/reallocated sectors and errors independently. Firmware attributes differ between SATA, NVMe and USB bridges, and unsupported fields remain unavailable. The serial parser accepts both `Serial Number:` and `Serial number:` labels in smartctl text (common in SCSI/USB reports) and trims surrounding whitespace. If no serial is provided, a 16-hex-digit `LU WWN Device Id:` or `WWN Device Id:` (spaces ignored, hex lowercased) is used as `wwn:<hex>`. Common non-unique serial placeholders (`UNKNOWN`, `N/A`, `NONE`, `UNAVAILABLE`, `NOT AVAILABLE`, `NOT SPECIFIED`, `To Be Filled By O.E.M.`, and zero-only or all-`F` serials; case-insensitive) are ignored; a valid WWN can then be used instead. All-zero and all-`F` WWNs (including spaced smartctl output) are also ignored as non-unique sentinel identifiers. An unusable or absent WWN falls back to the explicit device path, which is not stable across reboots. Existing real serial-based IDs retain precedence, so older history is not silently relabeled. This parses an identifier already present in an explicitly requested SMART report; it does not discover /dev/disk/by-id links, verify WWN uniqueness, or determine whether a USB bridge supports safe standby probing.

Full historical SMART self-test log, automatic snapshot schedule, per-drive never-wake policies and fleet-wide aggregate health assessment are tracked by separate roadmap issues. This implementation does not automatically collect new snapshots. Reports are local and read-only; `status` shows the number of currently active SMART alert conditions from `alerts.state` and when they were last notified, or `unavailable` when none are active.

## Extended write, wear and erase metrics

```sh
disk-watch.sh health --format metrics-tsv
disk-watch.sh history --device MY-DISK-SERIAL --format metrics-tsv
```

This read-only format adds the following fields after the original thirteen columns. The same format is available with `disks`, `health`, `history` and `report`.

| Columns | Meaning |
| --- | --- |
| `interface` | SMART report family: `nvme`, `sata`, `ata`, `scsi` or `unavailable`. USB bridges can present a translated report. |
| `write_counter`, `write_raw`, `bytes_per_unit` | Counter name, reported integer and scale. NVMe Data Units Written uses 512,000 bytes per unit. ATA `Host_Writes_32MiB` uses 33,554,432 bytes per unit. ATA `Total_LBAs_Written` uses the reported logical sector size when available. Unrecognized vendor counters are left unavailable. |
| `wear_counter`, `wear_raw` | NVMe `Percentage Used` is reported directly and can exceed 100%. ATA `Percent_Lifetime_Remain` uses the normalized VALUE in the range 0–100 and derives wear as 100 minus VALUE. |
| `erase_counter`, `erase_raw` | Reported average erase cycles per block when exposed under the explicit ATA `Avg_Block-Erase_Count` or `Average_Block-Erase_Count` label. |
| `write_bytes`, `write_provenance` | Integer byte conversion and its provenance. The NVMe firmware count itself has a resolution of 512,000 bytes. |
| `wear_provenance`, `erase_provenance` | `reported`, `derived` or `unavailable` for each normalized metric. Temperature (°C), power-on hours, sector counts and media errors in the original columns are reported when present. |
| `write_delta_bytes` | Derived bytes between adjacent comparable samples for the same saved serial/WWN and model, with strictly increasing UTC timestamps and identical counter source and scale. |

A decreasing counter marks a reset or possible wrap. Its delta is unavailable and that sample establishes a new baseline. Missing counters, volatile device-path IDs, changed scales and non-increasing timestamps also produce unavailable deltas. Retention can remove the previous sample. Erase averages cannot be converted into bytes deleted, TRIM counts or total NAND erases. All unavailable fields use the literal `unavailable`.

`--format tsv` retains its original thirteen columns. A release older than this schema cannot append to a migrated history. Before downgrading, keep a private copy of the extended file and prepare a legacy copy using `cut -f 1-13` while no refresh is running. This retains the original public fields.

## CSV, JSONL and Prometheus textfile export (#30)

```sh
disk-watch.sh disks --format csv > disks.csv
disk-watch.sh history --device MY-DISK-SERIAL --format jsonl > history.jsonl
disk-watch.sh report --since 2026-10-01 --format csv > report.csv
disk-watch.sh health --format prometheus > /var/lib/node_exporter/textfile/disk_watch.prom   # optional, manual
```

Exports are read-only renderings of the saved history. They never call `smartctl` or `journalctl`, never create or modify state, cannot be combined with `--refresh`/`--wake-ok`, and are not available for `status`. They use only Bash and awk (no Python, Node or `jq`). Output goes to stdout; Disk Watch never installs a collector, timer or Prometheus configuration. Redirecting to a node_exporter textfile directory is a manual step; write to a temporary file and `mv` it if the collector may read concurrently.

**Schema (CSV and JSONL):** the 26 `--format metrics-tsv` columns, same names and order (13 original fields followed by the write, wear and erase fields; see above). Timestamps are UTC `YYYY-MM-DDTHH:MM:SSZ`. Units are in the column names or as documented above (`temperature_c` in °C, `gb_written` in decimal GB, `*_bytes` in bytes).

- **CSV:** header row, RFC 4180 quoting (CRLF is not added; lines end in LF). Missing data is the literal `unavailable`, never an empty cell or zero. Text columns beginning with `=`, `+`, `-` or `@` are prefixed with `'` so that spreadsheets do not execute device-supplied strings as formulas; this alters those values.
- **JSONL:** one JSON object per line, no header. Missing data is `null`. Numeric metric columns are JSON numbers when they have at most 15 digits, otherwise strings (to avoid precision loss in 64-bit counters). IDs, models and statuses are always strings. Control characters are escaped.
- **Prometheus textfile** (`disks` and `health` only; latest reading per disk): gauges `disk_watch_smart_snapshot_timestamp_seconds`, `disk_watch_smart_health_passed` (1 passed, 0 failed), `..._temperature_celsius`, `..._power_on_hours`, `..._reallocated_sectors`, `..._pending_sectors`, `..._media_errors`, `..._wear_percent` and `..._written_bytes`, labelled `id`, `device`, `model`. Unavailable values are **omitted**, not exported as zero. Samples are the last saved snapshot, not live; use the snapshot timestamp metric to detect stale data.

Exports contain disk serials/WWNs and model names (the same data as `snapshots.tsv`), but no Telegram tokens or configuration. Treat them as private when sharing. Verified offline with mocked history (`bash tests/test-health.sh`): escaping, missing data, filters, empty history, invalid option combinations, no hardware calls and unchanged history. Not verified on real hardware, node_exporter or Prometheus servers. Snapshot events other than SMART rows (journal alerts) are not yet persisted and therefore not exported.

## Format, privacy and retention

By default, history grows by appending rows to a private TSV with permissions `600` (within a private `health/` directory); it stores serials and model names, not Telegram tokens. Before any live SMART probe, refresh now rejects a directly symlinked state or health directory, a symlinked snapshot or lock file, and non-regular snapshot/lock targets (such as FIFOs). These checks are repeated before writing; the lock is opened without truncating an existing regular file. Refresh also walks existing ancestors of the state/health directory and refuses symlinks or non-directory components (including relative --state-dir paths). Use a trusted state directory and trusted parent paths: these best-effort checks do **not** eliminate concurrent path-replacement races. Existing setups using a symlink as the state directory must switch to its real directory path for refresh; cached reads remain unchanged. Back it up if the history matters to you; a new host with no snapshots will not show historical metrics. Pruning requires the explicit retention option above. Device names such as `/dev/sda` are not persistent identities; a changed device path can make a non-serial sample look like a different disk.

The installer and updater preserve `/etc/disk-watch.conf`, existing kernel cursor state and previous snapshot records. Production deployment is **manual**, one host at a time, with backup/preflight and post-install Telegram checks. See [operations](operations.md).

For non-Linux/unusual smartctl output, parsing is best-effort: if the report cannot be read, it returns an error without saving a new snapshot. Mocks of NVMe, ATA and synthetic SCSI/USB serial-label variants are tested in CI; this is **not** hardware certification, a USB standby-safety probe or a full NVMe JSON parser.

### Placeholder serial formatting (partial #23)

A firmware serial containing only zeroes or only `F` hexadecimal characters, with separators such as `:`, `-`, `_`, `.` or whitespace, is not considered a stable identity. A valid WWN can be used instead; otherwise the explicit device path remains a non-stable fallback. Genuine serials containing other characters are preserved unchanged. This does not probe USB bridge standby support.
