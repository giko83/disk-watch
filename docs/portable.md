# Portable, no-install CLI

Disk Watch can run directly from a checkout or extracted source tree without installing a systemd service or writing to `/usr/local/sbin` or `/etc`. This is a **one-shot kernel-journal check**, not a cross-platform journal backend. Build the portable archive locally or download the archive and checksum from a release that includes both assets.

## Prerequisites

- Linux with Bash, `journalctl` and a readable **systemd kernel journal** for `init` and `check`.
- Basic utilities: `mkdir`, `chmod`, `flock`, `grep`, `sed`, `tail`, `cut`, `wc`, `mv` and `hostname`.
- Choose a notification transport: working `sendmail` for `mail`, or `curl` for `telegram`.
- **No root, systemd timer, Git, database, Python or Node.js is required at runtime** if the invoking user can read the kernel journal and write to its chosen state directory. Many Linux installations restrict journal access to privileged users; check local policy rather than broadly weakening permissions.

If `journalctl` is missing or its kernel journal is not readable, `init`/`check` fail with a diagnostic. Portable mode does **not** invent kernel events or silently substitute a different backend.

## Download a portable release

Download `disk-watch-portable.tar.gz` and `disk-watch-portable.tar.gz.sha256` from the same [GitHub release](https://github.com/giko83/disk-watch/releases). Verify the checksum in the download directory before extracting.

```sh
sha256sum -c disk-watch-portable.tar.gz.sha256
tar -xzf disk-watch-portable.tar.gz
cd disk-watch-portable
bash ./disk-watch.sh --help
```

When a maintainer explicitly publishes a GitHub release from a tag containing the portable archive workflow, Actions builds and verifies both assets from the tagged checkout and attaches them to that release. Pull requests run the same build and expose the pair as a workflow artifact. If an asset upload fails partway, inspect the release assets against the verified workflow artifact, remove any incomplete asset and upload the missing file from that artifact. The workflow leaves existing release assets intact.

## Create a portable archive (optional)

From a checkout, run the offline builder:

```sh
bash scripts/build-portable.sh
(cd dist && sha256sum -c disk-watch-portable.tar.gz.sha256)
tar -xzf dist/disk-watch-portable.tar.gz
cd disk-watch-portable
bash ./disk-watch.sh --help
```

The builder needs Bash and GNU `tar`, `gzip`, `sha256sum` and coreutils; no Git, root or network. Notes:

- Optional output path: `bash scripts/build-portable.sh "/tmp/disk watch.tar.gz"`.
- The archive contains an explicit list of public files (CLI, example config, docs, license). It never contains your config, tokens, cursor, state or Git metadata.
- Builds are reproducible: identical sources give byte-identical archives.
- The `.sha256` file detects corruption, not tampering; it is not a signature.
- The builder refuses symlinked or hard-linked inputs and outputs, and writes through a staging directory so a failed build leaves the previous archive intact. The archive and checksum are replaced one after the other, not atomically.

Run `init` and `check` from the extracted directory with your private config and state directory **outside** the archive, as described below. Runtime kernel monitoring still needs an accessible `journalctl` and a chosen notification transport. The builder does not install or update services.

## Run once, without installation

Save a trusted config outside the checkout, for example `$HOME/.config/disk-watch/config`, and restrict it to the invoking user (`chmod 600`). The config is **sourced as Bash**, so only use a file you control. Start from `disk-watch.conf.example`; for example:

```bash
HOST_LABEL=portable-linux
TRANSPORT=mail
# Or use TRANSPORT=telegram and set TG_BOT_TOKEN / TG_CHAT_ID privately.
```

From the source tree, initialize the cursor and perform a check:

```sh
bash ./disk-watch.sh --help
bash ./disk-watch.sh --config "$HOME/.config/disk-watch/config" --state-dir "$HOME/.local/state/disk-watch" init
bash ./disk-watch.sh --config "$HOME/.config/disk-watch/config" --state-dir "$HOME/.local/state/disk-watch" check
```

The notification-only commands `test` and `smart` do not require a writable state directory or create a cursor/lock directory. They still need a trusted config and the selected notification transport. `smart` forwards a smartd-provided alert; it does not run a SMART disk test.

`init` deliberately starts monitoring **after** the latest existing kernel event; historical events are not replayed. It preserves an existing cursor. `check` is an alias for the existing `scan` command and advances the cursor only after notification delivery succeeds. The default command remains `scan` for backward compatibility. State and lock files are created under the selected directory. New state directories and files use private permissions; existing directories are **not chmodded** by the CLI, so choose a directory with appropriate access controls.

Options can appear before or after the command, including for the report commands (`status`, `disks`, ...). The CLI takes precedence over `DISK_WATCH_CONFIG` and `DISK_WATCH_STATE_DIR` environment variables; the state directory also falls back to `STATE_DIR` inside the config, then `/var/lib/disk-watch`. Paths containing spaces are supported when quoted.

## Schedule externally (optional)

On Debian, Ubuntu and Proxmox, the existing systemd timer installation remains supported. For a no-install workflow, run the `check` command from an existing scheduler such as cron, **only after** manually initializing the cursor. Example user crontab entry (replace paths with absolute paths appropriate to the host):

```cron
* * * * * /bin/bash /home/user/disk-watch/disk-watch.sh --config /home/user/.config/disk-watch/config --state-dir /home/user/.local/state/disk-watch check
```

Use an account with journal access and a writable state directory. Cron's environment can differ from an interactive shell; specify absolute paths and configure the chosen notification transport. For paths containing spaces, quote them appropriately. The built-in `flock` prevents overlapping scans of the same state directory.

## Limits and safe behavior

- No SMART test is started by `check`; SMART remains separately integrated through `smartd`.
- The kernel journal and persistent cursor are still required; unsupported Linux distributions without journald need a future backend.
- Journal read errors cause a failure and leave the cursor unchanged. **Journal rotation or an expired cursor can still create a gap that the current monitor does not always detect**; review the kernel journal and reinitialize the cursor only deliberately.
- The portable workflow does not update installed production services. Keep configs and tokens out of Git and avoid using a world-readable state directory.
- The no-install CLI requires journal access even when there is no running systemd scheduler. On a system without `journalctl` or a readable kernel journal, use cached health reports if available.

## Cached health reports in portable mode

The portable source archive includes `disk-watch-health.sh`. Run `bash disk-watch.sh --config "$HOME/.config/disk-watch/config" status` or `disks`: they use the same state directory as `check` and never contact disks. An explicit `health --device /dev/DEVICE --refresh --wake-ok` operation requires optional `smartctl` and device permissions, and may wake a sleeping disk. See [health guide](health.md).
