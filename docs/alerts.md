# SMART threshold alerts

```sh
disk-watch.sh alerts --dry-run   # show decisions; sends nothing, saves nothing
disk-watch.sh alerts             # notify via the configured transport
```

`alerts` evaluates the **saved** SMART snapshots (`<state>/health/snapshots.tsv`). It never calls `smartctl`, never wakes a disk and does not read the journal. Snapshots exist only after an explicit `health --refresh --wake-ok`, so the alerts describe the last saved data (each message states the snapshot time and that it is not a live scan). When scheduled readings are configured (`SMART_READINGS`, see [quality](quality.md)), the hourly timer runs `alerts` after each successful reading; otherwise run it from your own scheduler. Growth rules compare with the first reading, or with the start of a window when `ALERT_GROWTH_WINDOW_DAYS` is set. Existing raw kernel alerts (`scan`/`check`) are unchanged.

## Rules and defaults

| Metric | Warning | Critical |
| --- | --- | --- |
| temperature (`TEMP`) | value >= 55 | >= 65 |
| pending sectors (`PENDING`) | value >= 1 | >= 20 |
| reallocated sectors (`REALLOCATED`) | growth >= 1 | growth >= 20 |
| media errors (`MEDIA_ERRORS`) | growth >= 1 | growth >= 10 |
| wear percent (`WEAR`) | value >= 80 | >= 95 |
| firmware health | - | `failed` |

Growth is the latest value minus the **oldest saved numeric value** for that disk ID. Consequences: once a disk gains one reallocated sector the warning stays active and repeats every `ALERT_COOLDOWN_HOURS`; and `--retain-per-disk` can delete the oldest reading, which moves the baseline and can make an alert "recover" although the disk did not improve. Set variables `ALERT_<METRIC>_WARN|CRIT` (absolute) or `ALERT_<METRIC>_GROWTH_WARN|GROWTH_CRIT` in the config to an integer or `off`; per-device overrides use `ALERT_DEVICE_THRESHOLDS["<saved id>:<RULE>"]=N`. Invalid values abort the run.

## Event types and deduplication

One message per run lists all events: `NEW`, `ESCALATED` (warning to critical), `IMPROVED` (critical to warning), `REPEAT` and `RECOVERED`. A condition that persists is repeated only after `ALERT_COOLDOWN_HOURS` (24) for warnings and `ALERT_CRITICAL_REPEAT_HOURS` (6) for critical, so critical events are never silenced indefinitely. State is kept in `<state>/alerts.state` (mode 600); it is saved only after the notification is accepted, so a failed delivery is retried on the next run. Values that are `unavailable` never raise an alert and never clear one.

## Limits

Verified only with mocked history and mocked `sendmail` (`bash tests/test-alerts.sh`), not on real hardware, Telegram or Proxmox notifications. Thresholds are generic and not vendor-specific. A disk that stops being snapshotted keeps its last state (no "stale data" alert). Path-based IDs may change across reboots (see #23) and would appear as a new disk. Self-test results, journal events and power policy are out of scope.
