# Disk Watch

Disk Watch tells you when a disk on a Linux server starts failing. It is a few Bash scripts for Debian and Proxmox VE: no daemon, no database, no Python.

Every minute a systemd timer reads the new kernel messages and sends you a Telegram message (or a local mail) when it finds:

- **storage errors**: I/O errors, medium errors, uncorrectable reads, NVMe and ATA errors;
- **disconnects, reconnects and link resets** of SATA, USB and NVMe devices.

It also **tells you when it breaks** (and when it recovers), sends a **daily "still alive" summary**, forwards **smartd warnings**, keep a **history of SMART readings** you take on demand, and raise **threshold alerts** (temperature, pending and reallocated sectors, wear) from that history.

> Disk Watch is an early warning, not a backup. It is used in a homelab and tested with offline mocks; it is not validated on every disk, USB bridge or kernel.

## Quick start

On a Debian or Proxmox host, as root:

```sh
apt-get install -y git curl                      # curl only for Telegram
git clone https://github.com/giko83/disk-watch.git /opt/disk-watch
install -m 600 /opt/disk-watch/disk-watch.conf.example /etc/disk-watch.conf
nano /etc/disk-watch.conf                        # set HOST_LABEL, TRANSPORT, Telegram token and chat
bash /opt/disk-watch/update.sh                   # installs the newest release
/usr/local/sbin/disk-watch.sh test               # you should receive a test message
```

The installer copies six scripts to `/usr/local/sbin/`, seven units to `/etc/systemd/system/` and enables `disk-watch.timer` (scan every minute), `disk-watch-daily.timer` (summary at 08:00) and `disk-watch-selftest.timer` (hourly: reads results of open SMART self-tests and starts scheduled ones; with the default config it starts nothing). It never touches your config, `/etc/smartd.conf` or the monitor state in `/var/lib/disk-watch/`.

## Update

Run on each server:

```sh
sudo bash /opt/disk-watch/update.sh --check     # what would change; installs nothing
sudo bash /opt/disk-watch/update.sh             # install the newest release
sudo bash /opt/disk-watch/update.sh --rollback  # back to the version installed before
```

Servers install only tagged releases (`--version v0.2.0` for a specific one), never work in progress on `main`. After installing, `update.sh` runs one test scan; if it fails, the previous version is reinstalled automatically. Your config and state are never touched. Details: [docs/operations.md](docs/operations.md).

## Configuration

`/etc/disk-watch.conf` is a Bash file owned by root with mode `600`; the installer refuses anything more permissive. Minimal Telegram setup:

```sh
HOST_LABEL=my-server
TRANSPORT=telegram
TG_BOT_TOKEN='123456:ABC...'
TG_CHAT_ID='123456789'
```

Use `TRANSPORT=mail` to hand messages to the local `sendmail`, for example to reach Proxmox Notifications. All options are in [docs/configuration.md](docs/configuration.md).

## Commands

| Command | What it does | Touches disks? |
| --- | --- | --- |
| `disk-watch.sh scan` | Check new kernel messages and notify (what the timer runs) | No |
| `disk-watch.sh init` | Start monitoring from now, without replaying old messages | No |
| `disk-watch.sh test` | Send a test notification | No |
| `disk-watch.sh smart` | Forward a smartd warning (called by smartd) | No |
| `disk-watch.sh daily` | Send the daily summary (run by `disk-watch-daily.timer`) | No |
| `disk-watch.sh failed` | Report that the monitor failed (run by systemd) | No |
| `disk-watch.sh status` | Cursor, snapshot and alert summary | No |
| `disk-watch.sh disks` | Last saved SMART reading per disk | No |
| `disk-watch.sh history --device ID` | All saved readings for one disk | No |
| `disk-watch.sh quality [--device ID]` | Counter trends over 7/30/90 days and a 0-100 risk score per disk | No |
| `disk-watch.sh devices` | Disks with their persistent `/dev/disk/by-id` path, bus and wake policy | No |
| `disk-watch.sh devices --probe --device /dev/X --wake-ok` | Ask one disk which SMART features and standby check it supports | Only if it ignores standby |
| `disk-watch.sh health --device /dev/X --refresh --wake-ok` | Take a SMART reading now and save it | **Yes, may wake it** |
| `disk-watch.sh smart-test start --device /dev/X --type short\|long --wake-ok [--yes]` | Preview, then start a SMART self-test | **Yes, wakes it** |
| `disk-watch.sh smart-test status` | Saved state of the last self-test per disk | No |
| `disk-watch.sh smart-test check` | Read results of pending self-tests and notify on problems | Only disks already awake |
| `disk-watch.sh smart-test history --format csv\|jsonl` | Export the self-test log | No |
| `disk-watch.sh smart-test run-scheduled` | Hourly timer: `check`, then start tests due in `SELFTEST_SCHEDULE` (off by default) | Only `allow-scheduled` disks |
| `disk-watch.sh alerts [--dry-run]` | Check saved readings against thresholds and notify | No |

Installed path is `/usr/local/sbin/disk-watch.sh`; run it with `sudo`. `--help` lists every option.

## Is it working?

- **Monitor broken** (journal unreadable, script error): systemd runs `disk-watch.sh failed`, which sends `DISK WATCH FAILING` with the last log lines, repeated every 6 hours while it lasts. The next good scan sends `DISK WATCH RECOVERED`.
- **Every morning** each host sends `Disk Watch daily - HOST - OK` with its last successful scan and active SMART alerts. **No summary from a host means that host or its notifications are down.** Turn it off with `DAILY_REPORT=off`.
- By hand: `systemctl status disk-watch.service` and `journalctl -u disk-watch.service -n 30`.

## SMART

There are two independent ways to get SMART information:

1. **smartd forwarding.** Add `-M exec /usr/local/sbin/disk-watch-smart.sh` to your rules in `/etc/smartd.conf` (keep `-m root`). smartd decides when to check; Disk Watch only delivers the message. The installer never edits `smartd.conf`.
2. **On-demand readings.** `health --refresh --wake-ok` runs `smartctl -a` once on the disk you name and appends a row to `/var/lib/disk-watch/health/snapshots.tsv`. Readings are also taken by the hourly timer for disks you list in `SMART_READINGS` (off by default, sleeping disks skipped), followed by `alerts`. See [docs/health.md](docs/health.md) and [docs/alerts.md](docs/alerts.md).

**Sleeping USB disks:** many USB-SATA bridges ignore smartd's `-n standby`, so any SMART access can spin the disk up. Read [docs/smart-usb-standby.md](docs/smart-usb-standby.md) before enabling SMART on backup disks that should stay asleep.

## Without installing

`disk-watch.sh` also runs straight from a checkout or from the portable archive on the [releases page](https://github.com/giko83/disk-watch/releases), with your own config and state directory and, for example, cron. See [docs/portable.md](docs/portable.md).

## Known limitations

- If the server is down or cannot send messages at all, it cannot report it: the only sign is a missing daily summary.
- Journal rotation can drop messages between two runs; Disk Watch does not detect that gap.
- A Telegram "accepted" response or a queued mail does not prove that someone read the message.
- Disk names in disconnect events are best-effort and marked low confidence.
- SMART self-tests run only on demand or on a schedule you configure per disk (`SELFTEST_SCHEDULE`, off by default). See [docs/selftest.md](docs/selftest.md).

## Documentation

| Topic | File |
| --- | --- |
| Install, update, rollback, troubleshooting | [docs/operations.md](docs/operations.md) |
| All configuration options | [docs/configuration.md](docs/configuration.md) |
| SMART readings, reports and exports | [docs/health.md](docs/health.md) |
| SMART self-tests on demand | [docs/selftest.md](docs/selftest.md) |
| Disks, persistent paths and capabilities | [docs/devices.md](docs/devices.md) |
| Disk quality: trends and risk score | [docs/quality.md](docs/quality.md) |
| SMART threshold alerts | [docs/alerts.md](docs/alerts.md) |
| Disconnect and reset events | [docs/events.md](docs/events.md) |
| SMART and sleeping USB disks | [docs/smart-usb-standby.md](docs/smart-usb-standby.md) |
| Running without installation | [docs/portable.md](docs/portable.md) |
| Planned work | [docs/ROADMAP.md](docs/ROADMAP.md) |
| Release notes | [CHANGELOG.md](CHANGELOG.md) |

## Development

Every change needs an offline test. The suites mock `journalctl`, `smartctl`, `curl` and `sendmail`; they never touch real disks, send messages or change systemd.

```sh
for f in disk-watch.sh disk-watch-health.sh disk-watch-selftest.sh disk-watch-devices.sh disk-watch-quality.sh install.sh update.sh scripts/*.sh tests/*.sh; do bash -n "$f"; done
sh -n disk-watch-smart.sh
for t in tests/test-*.sh; do bash "$t"; done
```

GitHub Actions runs the same checks on Ubuntu 22.04/24.04 and Debian 12/13. A merge to `main` does not deploy anything: servers install a release only when you run `update.sh` on them. To publish a release, tag `main` as `vX.Y.Z` and create a GitHub release. Never commit `/etc/disk-watch.conf` or tokens.

MIT licensed.
