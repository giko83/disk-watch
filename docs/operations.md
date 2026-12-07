# Install, update and recover

This is the runbook for hosts that use the installed version (systemd timer). For running without installation see [portable](portable.md).

## What gets installed

| Path | Source | Mode |
| --- | --- | --- |
| `/usr/local/sbin/disk-watch.sh` | `disk-watch.sh` | 750 |
| `/usr/local/sbin/disk-watch-health.sh` | `disk-watch-health.sh` | 750 |
| `/usr/local/sbin/disk-watch-selftest.sh` | `disk-watch-selftest.sh` | 750 |
| `/usr/local/sbin/disk-watch-devices.sh` | `disk-watch-devices.sh` | 750 |
| `/usr/local/sbin/disk-watch-smart.sh` | `disk-watch-smart.sh` | 750 |
| `/etc/systemd/system/disk-watch.service` | `disk-watch.service` | 644 |
| `/etc/systemd/system/disk-watch.timer` | `disk-watch.timer` (every minute) | 644 |
| `/etc/systemd/system/disk-watch-failure.service` | runs `disk-watch.sh failed` when the scan fails (`OnFailure=`) | 644 |
| `/etc/systemd/system/disk-watch-daily.service`, `.timer` | daily summary at 08:00 | 644 |
| `/etc/systemd/system/disk-watch-selftest.service`, `.timer` | hourly `smart-test run-scheduled`: reads results of open self-tests, starts scheduled ones (none unless `SELFTEST_SCHEDULE` is set) | 644 |

Never written by the installer or the updater: `/etc/disk-watch.conf`, `/etc/smartd.conf`, anything in `/var/lib/disk-watch/` except `deploy.state` (which version is installed).

## First installation

```sh
sudo apt-get install -y git curl
sudo git clone https://github.com/giko83/disk-watch.git /opt/disk-watch
sudo install -m 600 /opt/disk-watch/disk-watch.conf.example /etc/disk-watch.conf
sudo nano /etc/disk-watch.conf
sudo bash /opt/disk-watch/update.sh             # installs the newest release
sudo /usr/local/sbin/disk-watch.sh test
```

On first install the monitor runs `init`, so it starts from the current end of the kernel journal and does not replay old errors.

`update.sh` picks the version and calls `install.sh` from it. What `install.sh` does, in order (`bash install.sh --preflight` runs step 1 alone, without root):

1. **Preflight** (also available alone with `--preflight`): required files present, regular and not symlinked or hard-linked; Bash syntax of every script; required commands (`systemctl`, `journalctl`, `flock`, GNU `stat`, `find`, `sha256sum`, ...); the unit files and the smartd adapter point to the installed paths.
2. **Config check**: `/etc/disk-watch.conf` exists, is a regular file owned by root, mode `600` or `400`. A `640` config is refused; fix it with `sudo chmod 600 /etc/disk-watch.conf`.
3. **Install** the files, `systemctl daemon-reload`, `init` if no cursor exists, `systemctl enable --now disk-watch.timer disk-watch-daily.timer disk-watch-selftest.timer`.

If step 1 or 2 fails, installed files are untouched.

## Update

Always run on the server itself:

| Command | Effect |
| --- | --- |
| `sudo bash /opt/disk-watch/update.sh --check` | Shows installed and target version and the commits in between. Installs nothing. |
| `sudo bash /opt/disk-watch/update.sh` | Installs the newest release tag (`vX.Y.Z`). Same as `--latest`. |
| `sudo bash /opt/disk-watch/update.sh --version v0.2.0` | Installs exactly that release, also an older one. |
| `sudo bash /opt/disk-watch/update.sh --rollback` | Reinstalls the version installed before the last update. Running it again goes forward again. |
| `sudo bash /opt/disk-watch/update.sh --main` | Installs the tip of `main`, unreleased. Only for testing. |

`--check` combines with `--version`, `--latest` and `--main`.

What happens:

1. The checkout must have no local changes, otherwise nothing is done.
2. `git fetch` of tags and branches, with repository hooks and fsmonitor disabled (the updater runs as root).
3. The chosen commit is checked out (detached) and `install.sh --preflight` and `install.sh` run **from that version**.
4. A test scan runs: `systemctl start disk-watch.service`. It reads the journal and sends any pending alert, exactly like the timer.
5. If step 3 or 4 fails, the previously installed commit is checked out and installed again, and the command exits with an error. If that also fails, the message says so explicitly: monitoring may be down.
6. On success, `/var/lib/disk-watch/deploy.state` records the installed and the previous version; `--rollback` uses it.

After an update, confirm the notification path:

```sh
sudo /usr/local/sbin/disk-watch.sh test
```

The update is not atomic: between copying files and the test scan the old and new files can briefly coexist. The timer runs at most once a minute and holds a lock, so in practice a scan sees either version.

## Publishing a release

On your own machine, after merging to `main` and checking CI:

```sh
git checkout main && git pull
git tag -a v0.2.0 -m "Disk Watch v0.2.0"
git push origin v0.2.0
```

Then create the GitHub release from the tag; the workflow attaches the portable archive. Servers see the new version at their next `update.sh`.

## Replacing an old installation

Versions before the release-based updater have no `deploy.state`. Run the normal update on that host: with nothing recorded, the target release is always installed, and if that fails the commit currently checked out in `/opt/disk-watch` is reinstalled. `--rollback` works from the second update onwards. If the old checkout has local changes, inspect them and discard with `sudo git -C /opt/disk-watch checkout -- .` before updating. Make sure `/etc/disk-watch.conf` exists (root, mode 600) first.

## smartd integration

Back up `/etc/smartd.conf`, then add to each monitored-device rule, keeping `-m root`:

```text
-M exec /usr/local/sbin/disk-watch-smart.sh
```

smartd calls the adapter with no arguments; it runs `disk-watch.sh smart`, which sends `SMARTD_MESSAGE` for `SMARTD_DEVICE`. To test, add `-M test` temporarily, run `sudo smartd -q onecheck`, then remove it and restart smartmontools. This does not start a self-test, but it does query the disks. For USB disks that should sleep, read [smart-usb-standby](smart-usb-standby.md) first.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| No daily summary from a host | Host down, network or Telegram/mail broken, or timer disabled: `systemctl list-timers 'disk-watch*'`. |
| `DISK WATCH FAILING` received | The message contains the last log lines. Fix the cause; the next good scan sends `DISK WATCH RECOVERED`. |
| `Cannot read kernel journal` | `sudo journalctl -k -n 5` works? Investigate the journal before touching the cursor. |
| `Run init first` | `kernel.cursor` is missing; `sudo /usr/local/sbin/disk-watch.sh init` starts from now (older errors are skipped). |
| Telegram not received | `sudo /usr/local/sbin/disk-watch.sh test`; check token format and chat id privately. |
| `Config check failed` during update | Fix owner and mode: `sudo chown root:root /etc/disk-watch.conf && sudo chmod 600 /etc/disk-watch.conf`. |
| `Preflight failed: ... hardlinked` | A file in the checkout has another hard link; replace it with a fresh copy (`git checkout -- FILE`). |
| `Update to ... failed; reinstalling ...` | The new version did not pass preflight or the test scan; the old one is back. Read the lines above it and `journalctl -u disk-watch.service -n 30`. |
| `No release tag found` | The checkout has no `vX.Y.Z` tags yet; use `--main` or publish a release. |
| SMART warnings | `sudo journalctl -u smartmontools -n 100 --no-pager` |
