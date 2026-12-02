# Install, update and recover

This is the runbook for hosts that use the installed version (systemd timer). For running without installation see [portable](portable.md).

## What gets installed

| Path | Source | Mode |
| --- | --- | --- |
| `/usr/local/sbin/disk-watch.sh` | `disk-watch.sh` | 750 |
| `/usr/local/sbin/disk-watch-health.sh` | `disk-watch-health.sh` | 750 |
| `/usr/local/sbin/disk-watch-smart.sh` | `disk-watch-smart.sh` | 750 |
| `/etc/systemd/system/disk-watch.service` | `disk-watch.service` | 644 |
| `/etc/systemd/system/disk-watch.timer` | `disk-watch.timer` | 644 |

Never written by the installer or the updater: `/etc/disk-watch.conf`, `/etc/smartd.conf`, anything in `/var/lib/disk-watch/` except new backups.

## First installation

```sh
sudo apt-get install -y git curl
sudo git clone https://github.com/giko83/disk-watch.git /opt/disk-watch
sudo install -m 600 /opt/disk-watch/disk-watch.conf.example /etc/disk-watch.conf
sudo nano /etc/disk-watch.conf
bash /opt/disk-watch/install.sh --preflight      # read-only, no root needed
sudo bash /opt/disk-watch/install.sh
sudo /usr/local/sbin/disk-watch.sh test
```

On first install the monitor runs `init`, so it starts from the current end of the kernel journal and does not replay old errors.

What `install.sh` does, in order:

1. **Preflight** (also available alone with `--preflight`): required files present, regular and not symlinked or hard-linked; Bash syntax of every script; required commands (`systemctl`, `journalctl`, `flock`, GNU `stat`, `find`, `sha256sum`, ...); the unit files and the smartd adapter point to the installed paths.
2. **Config check**: `/etc/disk-watch.conf` exists, is a regular file owned by root, mode `600` or `400`. A `640` config is refused; fix it with `sudo chmod 600 /etc/disk-watch.conf`.
3. **Backup** of the currently installed five files into a new private directory under `/var/lib/disk-watch/backups/`, verified with SHA-256 before going on.
4. **Install** the five files, `systemctl daemon-reload`, `init` if no cursor exists, `systemctl enable --now disk-watch.timer`.

If any step before 4 fails, installed files are untouched.

## Update

```sh
sudo bash /opt/disk-watch/update.sh
```

`update.sh`:

1. refuses to continue if `/opt/disk-watch` has local changes (set `DISK_WATCH_REPO` to use another checkout);
2. runs `git pull --ff-only` with repository hooks and fsmonitor disabled;
3. checks again that the checkout is clean;
4. runs the **new** `install.sh --preflight`, then the new `install.sh`.

Things to know:

- It installs whatever is on the checked-out branch, normally `main`. Every merge is deployed at the next update.
- If preflight or install fails, the checkout has already moved forward. Installed files are untouched if preflight failed; the message prints the previous commit.
- It is not transactional and does not roll back by itself.

After each update, on each host:

```sh
systemctl list-timers disk-watch.timer
sudo journalctl -u disk-watch.service -n 20 --no-pager
sudo /usr/local/sbin/disk-watch.sh test
```

Update one host at a time and confirm the test message arrives before moving on.

## Roll back to the previous version

The installed files always come from a Git commit, so the simplest rollback is to install the previous commit. `update.sh` prints it on failure; otherwise look it up with `git -C /opt/disk-watch reflog -n 5`.

```sh
cd /opt/disk-watch
sudo git checkout PREVIOUS_COMMIT
sudo bash install.sh
sudo /usr/local/sbin/disk-watch.sh test
sudo git checkout main          # before the next update.sh: git pull fails on a detached checkout
```

Going back to `main` does not change installed files, but the next `update.sh` will install the newest `main` again: wait for a fix before updating that host. Do not delete or reset `kernel.cursor` to roll back code.

### Restoring from an installer backup

Each install also leaves a copy of the files it replaced in `/var/lib/disk-watch/backups/backup.<UTC time>.<random>/`, with `present.txt`, `absent.txt` and `SHA256SUMS`. These helpers work on such a directory; none of them changes the host:

```sh
SNAPSHOT=/var/lib/disk-watch/backups/backup.EXACT_NAME
sudo bash /opt/disk-watch/scripts/verify-installed-snapshot.sh "$SNAPSHOT"   # integrity check
sudo bash /opt/disk-watch/scripts/plan-installed-restore.sh "$SNAPSHOT"      # list what would be restored
```

To restore, copy each file listed as `RESTORE` back with `install`, keeping the mode from the table above, then `sudo systemctl daemon-reload && sudo systemctl restart disk-watch.timer`. Backups are never pruned automatically; remove old ones by hand once a version is confirmed stable.

## smartd integration

Back up `/etc/smartd.conf`, then add to each monitored-device rule, keeping `-m root`:

```text
-M exec /usr/local/sbin/disk-watch-smart.sh
```

smartd calls the adapter with no arguments; it runs `disk-watch.sh smart`, which sends `SMARTD_MESSAGE` for `SMARTD_DEVICE`. To test, add `-M test` temporarily, run `sudo smartd -q onecheck`, then remove it and restart smartmontools. This does not start a self-test, but it does query the disks. For USB disks that should sleep, read [smart-usb-standby](smart-usb-standby.md) first.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| No messages at all | `systemctl status disk-watch.timer disk-watch.service --no-pager`; a failing service means `scan` exits with an error on every run. |
| `Cannot read kernel journal` | `sudo journalctl -k -n 5` works? Investigate the journal before touching the cursor. |
| `Run init first` | `kernel.cursor` is missing; `sudo /usr/local/sbin/disk-watch.sh init` starts from now (older errors are skipped). |
| Telegram not received | `sudo /usr/local/sbin/disk-watch.sh test`; check token format and chat id privately. |
| `Config check failed` during update | Fix owner and mode: `sudo chown root:root /etc/disk-watch.conf && sudo chmod 600 /etc/disk-watch.conf`. |
| `Preflight failed: ... hardlinked` | A file in the checkout has another hard link; replace it with a fresh copy (`git checkout -- FILE`). |
| SMART warnings | `sudo journalctl -u smartmontools -n 100 --no-pager` |
