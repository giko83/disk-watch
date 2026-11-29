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

The builder accepts an optional output path, including paths with spaces: `bash scripts/build-portable.sh "/tmp/disk watch.tar.gz"`. It requires Bash, GNU `tar`, `gzip`, `cp`, `mkdir`, `mktemp`, `chmod` and `sha256sum` but **not Git, root, a database, network or systemd** at build time. The builder normalizes tar entry order, timestamps (Unix epoch), numeric owner/group and file modes, and suppresses gzip filename/timestamp headers; rebuilding identical source bytes from different directories or umasks produces identical archive bytes. This does not prove source authenticity or guarantee identical output across arbitrary non-GNU tool implementations. The builder creates a companion `<archive>.sha256` file. Keep the two files together; the checksum records only the archive basename, so verification also works after moving them. A SHA-256 checksum detects accidental corruption but does **not** authenticate the source or replace a signed release. It packages an allowlisted set of public files: the CLI, sample config, README, license, changelog and documentation. It deliberately excludes the real config, tokens, cursor, state, Git metadata and systemd units. The resulting archive is a source bundle, not a compiled executable or a tagged release. Extract it into a directory you control. **Safety:** the builder refuses symlinked allowlisted source files and a symlinked `docs/` directory, rather than following links that could pull private bytes from outside the checkout. Replace such links with trusted regular files before building; no host configuration is modified. Offline regression tests exercise both refusal paths. The builder also refuses pre-existing symlinks, non-regular files (for example FIFOs) and hard links to packaged source files or the builder itself at either output path (archive or `.sha256`), before writing. This avoids blocked FIFO writes and accidental truncation of source content; existing regular archive outputs can still be rebuilt. Example: `bash scripts/build-portable.sh "/tmp/disk watch.tar.gz"` works with a regular output path, but fails if that file or its checksum path is a symlink. This is a best-effort guard, not race-proof protection: use an output directory you control. The archive and checksum are first generated in a temporary directory next to the output; failures in compression or hashing preserve existing artifacts and remove staging files. Before publication the builder rejects an empty checksum sidecar, even if the hashing command returned success, and checks the staged archive with `sha256sum -c`. A failed check leaves the previous archive and checksum untouched. To verify a distributed bundle yourself, run `(cd dist && sha256sum -c disk-watch-portable.tar.gz.sha256)`; this checks integrity, not authenticity. After both succeed, two separate `mv` operations publish them. **The pair is not atomically published**: avoid concurrent consumers during rebuilds and verify the checksum before distributing. `mv` is a build-only GNU coreutils prerequisite, not a runtime dependency.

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

Options can appear before or after the command. The CLI takes precedence over `DISK_WATCH_CONFIG` and `DISK_WATCH_STATE_DIR` environment variables; the state directory also falls back to `STATE_DIR` inside the config, then `/var/lib/disk-watch`. Paths containing spaces are supported when quoted.

## Schedule externally (optional)

On Debian, Ubuntu and Proxmox, the existing systemd timer installation remains supported. For a no-install workflow, run the `check` command from an existing scheduler such as cron, **only after** manually initializing the cursor. Example user crontab entry (replace paths with absolute paths appropriate to the host):

```cron
* * * * * /bin/bash /home/user/disk-watch/disk-watch.sh --config /home/user/.config/disk-watch/config --state-dir /home/user/.local/state/disk-watch check
```

Use an account with journal access and a writable state directory. Cron's environment can differ from an interactive shell; specify absolute paths and configure the chosen notification transport. For paths containing spaces, quote them appropriately. The built-in `flock` prevents overlapping scans of the same state directory.

## Offline compatibility coverage

CI checks Bash syntax, portable CLI, archive build/extraction and all nine offline mocked regression suites on Ubuntu 22.04/24.04 LTS runners and official Debian 12/13 container images. The Debian jobs run on an Ubuntu 24.04 runner with `docker run --network none --read-only --user UID:GID`, a read-only checkout mount, no additional capabilities, and a writable `/tmp` tmpfs with execution enabled for offline mock scripts; no disk devices are mounted. The runner downloads the Debian image before the network-isolated tests start; the tests themselves need no root, external network, real journals or disks; the installer preflight test mocks `journalctl` availability because base Debian containers do not ship journald. Locally, run `for test_script in tests/test-*.sh; do bash "$test_script"; done` from the repository root. The matrix is **not** a live Proxmox certification: non-journald hosts, real journal permissions, USB/SMART behavior and root-level installer/rollback still require separate validation. No runtime dependencies are added.

## Limits and safe behavior

- No SMART test is started by `check`; SMART remains separately integrated through `smartd`.
- The kernel journal and persistent cursor are still required; unsupported Linux distributions without journald need a future backend.
- Journal read errors cause a failure and leave the cursor unchanged. **Journal rotation or an expired cursor can still create a gap that the current monitor does not always detect**; review the kernel journal and reinitialize the cursor only deliberately.
- The portable workflow does not update installed production services. Keep configs and tokens out of Git and avoid using a world-readable state directory.
- The no-install CLI requires journal access even when there is no running systemd scheduler. On a system without `journalctl` or a readable kernel journal, use cached health reports if available.

## Cached health reports in portable mode

The portable source archive includes `disk-watch-health.sh`. Run `bash disk-watch.sh status --state-dir "$HOME/.local/state/disk-watch"` or `bash disk-watch.sh disks --state-dir "$HOME/.local/state/disk-watch"` without contacting disks. An explicit `health --device /dev/DEVICE --refresh --wake-ok` operation requires optional `smartctl` and device permissions, and may wake a sleeping disk. See [health guide](health.md).
