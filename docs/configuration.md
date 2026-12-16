# Configuration

Disk Watch reads one Bash file: `/etc/disk-watch.conf` when installed, or the file given with `--config FILE` / `DISK_WATCH_CONFIG`. The file is **sourced as Bash**, so it must be trusted: owned by root, mode `600` or `400`. The installer refuses a symlink, a non-root owner or any group/other permission, and never prints its content.

Start from [`disk-watch.conf.example`](../disk-watch.conf.example). Never commit the real file or paste tokens into issues.

## Notifications

| Variable | Default | Meaning |
| --- | --- | --- |
| `HOST_LABEL` | `hostname -s` | Name shown in every message. |
| `TRANSPORT` | `mail` | `telegram` (direct Bot API, needs `curl`) or `mail` (local `sendmail -t` to `root`). |
| `TG_BOT_TOKEN` | none | Telegram bot token, format `123456:ABC-def_...`. Passed to curl on stdin, not on the command line. |
| `TG_CHAT_ID` | none | Telegram chat or user id. |

With `TRANSPORT=mail` the message goes to `root` through whatever local mail setup exists. On Proxmox this can be forwarded to Proxmox Notifications. A queued mail is not proof of delivery.

## Kernel monitoring

| Variable | Default | Meaning |
| --- | --- | --- |
| `PATTERN` | see below | Extended regex (case-insensitive) matched against new kernel messages. A match sends a `DISK I/O ALERT`. |
| `STATE_DIR` | `/var/lib/disk-watch` | Where the journal cursor, locks, alert state and SMART history live. |
| `DAILY_REPORT` | `on` | `off` disables the daily summary sent by `disk-watch-daily.timer`. |
| `MONITOR_FAILURE_REPEAT_HOURS` | `6` | While the monitor keeps failing, repeat the `DISK WATCH FAILING` message after this many hours. |
| `TOPOLOGY_RESET_COOLDOWN_MINUTES` | `30` | Minimum minutes between two link-reset messages for the same controller. See [events](events.md). |

Default `PATTERN`:

```text
I/O error|medium error|uncorrectable|unrecovered|critical medium|Buffer I/O error|failed command|blk_update_request|nvme.*(error|timeout)|ata[0-9].*(error|exception|failed)
```

It also matches errors on `loop`, `sr` (optical) and other non-disk devices. If those cause noise on your host, narrow it in the config.

## SMART threshold alerts

Used only by `disk-watch.sh alerts`; details in [alerts](alerts.md). Each value is an integer or `off`.

| Variable | Default |
| --- | --- |
| `ALERT_TEMP_WARN` / `ALERT_TEMP_CRIT` | `55` / `65` (°C) |
| `ALERT_PENDING_WARN` / `ALERT_PENDING_CRIT` | `1` / `20` sectors |
| `ALERT_REALLOCATED_GROWTH_WARN` / `_CRIT` | `1` / `20` sectors more than the oldest saved reading |
| `ALERT_MEDIA_ERRORS_GROWTH_WARN` / `_CRIT` | `1` / `10` errors more than the oldest saved reading |
| `ALERT_WEAR_WARN` / `ALERT_WEAR_CRIT` | `80` / `95` % |
| `ALERT_COOLDOWN_HOURS` | `24`: repeat a persisting warning after this many hours |
| `ALERT_CRITICAL_REPEAT_HOURS` | `6`: repeat a persisting critical condition after this many hours |
| `ALERT_DEVICE_THRESHOLDS["ID:RULE"]` | Per-disk override, for example `ALERT_DEVICE_THRESHOLDS["WD-ABC123:TEMP_WARN"]=50` |

The daily summary time is a systemd setting: `sudo systemctl edit disk-watch-daily.timer` and set `[Timer]` / `OnCalendar=` (clear it first with an empty `OnCalendar=` line). The override survives updates.

## Wake policy

Controls whether Disk Watch may start a SMART read that could spin up a disk. Details and the USB-SATA example in [SMART without waking USB disks](smart-usb-standby.md).

| Variable | Default | Meaning |
| --- | --- | --- |
| `WAKE_POLICY_DEFAULT` | `allow-wake-on-demand` | Policy for disks without an entry. |
| `WAKE_POLICY["KEY"]` | | `never-wake`, `allow-wake-on-demand` or `allow-scheduled`. KEY is a `/dev` path (symlinks such as `/dev/disk/by-id/...` are resolved) or a saved disk ID. |

## SMART readings and quality score

| Variable | Default | Meaning |
| --- | --- | --- |
| `SMART_READINGS["/dev/disk/by-id/..."]` | none | Hours between scheduled SMART readings for that disk (1-9999). The disk also needs `WAKE_POLICY[...]=allow-scheduled`. A disk in standby is skipped, never woken. See [quality](quality.md). |
| `QUALITY_WEIGHT_<ITEM>` | see [quality](quality.md) | Points per unit for one item of the risk score, 0-100. |
| `ALERT_GROWTH_WINDOW_DAYS` | `0` (whole history) | Growth alerts compare with the newest reading at or before this many days ago. |

## SMART self-tests

| Variable | Default | Meaning |
| --- | --- | --- |
| `SELFTEST_SCHEDULE["/dev/disk/by-id/..."]` | none | Per-disk schedule in days, e.g. `"short:7 long:30"`. Empty means the timer never starts a test. The disk also needs `WAKE_POLICY[...]=allow-scheduled`. |
| `SELFTEST_HOURS` | `2-6` | Local hours `START-END` in which scheduled tests may start (end excluded; `22-4` wraps midnight). |
| `SELFTEST_NOTIFY` | `problems` | When `smart-test check` sends a notification: `problems` (failed or aborted tests), `all` (also completed ones) or `off`. |

## Command-line and environment overrides

| Setting | Command line | Environment | Config | Default |
| --- | --- | --- | --- | --- |
| Config file | `--config FILE` | `DISK_WATCH_CONFIG` | | `/etc/disk-watch.conf` |
| State directory | `--state-dir DIR` | `DISK_WATCH_STATE_DIR` | `STATE_DIR` | `/var/lib/disk-watch` |
| Updater checkout | | `DISK_WATCH_REPO` | | `/opt/disk-watch` |

The leftmost source that is set wins. The same rule applies to the report commands (`status`, `disks`, `health`, `history`, `report`); they ignore a config they cannot read, so they still work for unprivileged users.

## Files Disk Watch writes

All under the state directory, private (`700` directory, `600` files):

| File | Written by | Content |
| --- | --- | --- |
| `kernel.cursor` | `init`, `scan` | Position in the kernel journal. Advances only after a notification is accepted. |
| `last-scan-ok` | `scan` | Time of the last successful scan, shown in the daily summary. |
| `monitor.failed` | `failed`, `scan` | Present while the monitor is failing: first failure and last notice time. |
| `topology.state` | `scan` | Controllers currently known as disconnected, and reset cooldowns. |
| `alerts.state` | `alerts` | Active SMART alert conditions and when they were last notified. |
| `health/snapshots.tsv` | `health --refresh --wake-ok` | SMART reading history (serials, models, counters). |
| `health/counters.tsv` | `health --refresh`, scheduled readings | Degradation and usage counters per reading, for `quality`. |
| `selftest/log.tsv` | `smart-test start`, `smart-test check` | Self-tests started and their observed states, per disk ID. |
| `deploy.state` | `update.sh` | Installed and previous version, used by `--rollback`. |
| `*.lock` | all | Prevent overlapping runs. |

Do not delete `kernel.cursor` to "reset" Disk Watch: the next `init` starts from now and any error in between is never reported.
