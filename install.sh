#!/usr/bin/env bash
# Run as root from a local Git checkout. Existing configs and journal cursor are preserved.
set -euo pipefail

usage() {
  echo 'Usage: bash install.sh [--preflight]' >&2
}

if (($# > 1)) || { (($# == 1)) && [[ $1 != --preflight ]]; }; then
  usage
  exit 2
fi

cd "$(dirname "$0")"

# Read-only checks; safe to run as an unprivileged user before deploying.
preflight() {
  local file cmd links
  # A symlink in the checkout can redirect a root install to unreviewed
  # bytes outside the repository. Only regular source files are accepted.
  [[ -d scripts && ! -L scripts ]] || {
    echo "Preflight failed: unsafe scripts directory (symlink or non-directory)" >&2
    return 1
  }
  for file in install.sh disk-watch.sh disk-watch-health.sh disk-watch-smart.sh update.sh disk-watch.service disk-watch.timer scripts/backup-installed.sh scripts/check-config.sh scripts/verify-installed-snapshot.sh scripts/plan-installed-restore.sh scripts/rehearse-installed-restore.sh scripts/restore-installed.sh; do
    [[ -s "$file" ]] || { echo "Preflight failed: missing or empty $file" >&2; return 1; }
    [[ -f "$file" && ! -L "$file" ]] || {
      echo "Preflight failed: unsafe source file (symlink or non-regular): $file" >&2
      return 1
    }
    # A hard link can alias an unreviewed file outside this checkout, even
    # though the input appears regular and is not a symlink. Fail closed
    # before executing checkout helpers or replacing installed files.
    links=$(stat -c '%h' -- "$file") || {
      echo "Preflight failed: cannot inspect source link count: $file" >&2
      return 1
    }
    [[ $links == 1 ]] || {
      echo "Preflight failed: unsafe source file (hardlinked): $file" >&2
      return 1
    }
  done

  (bash -n disk-watch.sh && bash -n disk-watch-health.sh && bash -n install.sh && bash -n update.sh && bash -n scripts/backup-installed.sh && bash -n scripts/check-config.sh &&
   bash -n scripts/verify-installed-snapshot.sh && bash -n scripts/plan-installed-restore.sh &&
   bash -n scripts/rehearse-installed-restore.sh && bash -n scripts/restore-installed.sh) || {
    echo 'Preflight failed: invalid Bash syntax' >&2
    return 1
  }
  sh -n disk-watch-smart.sh || {
    echo 'Preflight failed: invalid SMART adapter syntax' >&2
    return 1
  }

  # Core runtime and deployment tools only. curl/sendmail/smartctl are optional
  # and depend on the selected notification and SMART integrations.
  for cmd in bash sh install systemctl journalctl flock grep sed tail cut wc mv mkdir chmod hostname cp mktemp dirname date stat sha256sum awk sort find cat cmp rm; do
    command -v "$cmd" >/dev/null 2>&1 || {
      echo "Preflight failed: required command not found: $cmd" >&2
      return 1
    }
  done

  # This installer deploys fixed unit names and executable paths. Detect
  # accidental drift before replacing installed files, without invoking
  # systemctl or adding a systemd-analyze dependency. Not a full unit parser.
  grep -Fxq 'ExecStart=/usr/local/sbin/disk-watch.sh scan' disk-watch.service || {
    echo 'Preflight failed: disk-watch.service ExecStart does not match the installed monitor' >&2
    return 1
  }
  grep -Fxq 'Unit=disk-watch.service' disk-watch.timer || {
    echo 'Preflight failed: disk-watch.timer does not target disk-watch.service' >&2
    return 1
  }

  # A matching line alone is insufficient: systemd may honor another active
  # directive later in the file. The shipped units use exactly one of each.
  # This is deliberately a narrow guard, not a full systemd unit parser.
  [[ $(grep -Ec '^[[:space:]]*ExecStart[[:space:]]*=' disk-watch.service) == 1 ]] || {
    echo 'Preflight failed: disk-watch.service has duplicate or missing ExecStart directives' >&2
    return 1
  }
  [[ $(grep -Ec '^[[:space:]]*Unit[[:space:]]*=' disk-watch.timer) == 1 ]] || {
    echo 'Preflight failed: disk-watch.timer has duplicate or missing Unit directives' >&2
    return 1
  }

  # smartd invokes this adapter without positional arguments. Validate the
  # fixed installed target so a valid but misdirected adapter cannot silently
  # drop SMART notifications after an upgrade.
  grep -Fxq 'exec /usr/local/sbin/disk-watch.sh smart' disk-watch-smart.sh || {
    echo 'Preflight failed: disk-watch-smart.sh does not forward to the installed SMART handler' >&2
    return 1
  }
}

if [[ ${1:-} == --preflight ]]; then
  preflight
  echo 'Preflight OK: local files, syntax, core commands and unit entry points. No installation performed.'
  exit 0
fi

[[ ${EUID} -eq 0 ]] || { echo 'Run with sudo' >&2; exit 1; }
preflight
test -s /etc/disk-watch.conf || { echo 'Create /etc/disk-watch.conf first; see README' >&2; exit 1; }
# Root install must never source a writable/untrusted Bash config. Check metadata
# before creating a backup or replacing installed files; do not print secrets.
bash ./scripts/check-config.sh /etc/disk-watch.conf

# Create a unique, root-private snapshot before replacing ANY installed files.
# Never copy host configuration, credentials, SMART rules or the journal cursor.
# Failed snapshots abort installation; a .complete marker is written last.
BACKUP_ROOT=/var/lib/disk-watch/backups
install -d -m 700 -- "$BACKUP_ROOT"
backup_dir=$(mktemp -d "$BACKUP_ROOT/backup.$(date -u +%Y%m%dT%H%M%SZ).XXXXXXXX")
if ! bash ./scripts/backup-installed.sh "$backup_dir" \
  /usr/local/sbin/disk-watch.sh \
  /usr/local/sbin/disk-watch-health.sh \
  /usr/local/sbin/disk-watch-smart.sh \
  /etc/systemd/system/disk-watch.service \
  /etc/systemd/system/disk-watch.timer; then
  echo "Backup failed; no installed files replaced. Incomplete snapshot: $backup_dir" >&2
  exit 1
fi
# A completed marker is not enough: independently verify the five-path
# manifest, private ownership/mode and every saved checksum immediately before
# replacing any installed file. If verification fails, leave host files alone.
if ! bash ./scripts/verify-installed-snapshot.sh "$backup_dir"; then
  echo "Snapshot verification failed; no installed files replaced. Inspect: $backup_dir" >&2
  exit 1
fi
echo "Pre-install snapshot verified: $backup_dir"

# Preserve pre-update timer state; on failure restore files and the prior
# timer enablement/activity. Rollback failure is fatal and requires manual review.
# Refuse states that cannot be faithfully restored before modifying any host file.
# systemctl returns nonzero for legitimate disabled/inactive states; classify the
# returned text rather than treating every nonzero exit as a missing unit.
timer_enabled=$(systemctl is-enabled disk-watch.timer 2>/dev/null) || enabled_rc=$?
timer_active=$(systemctl is-active disk-watch.timer 2>/dev/null) || active_rc=$?
case $timer_enabled in
  enabled|enabled-runtime|disabled|masked|static) ;;
  *) echo "Install refused: unsupported timer enablement state: $timer_enabled" >&2; exit 1 ;;
esac
case $timer_active in
  active|inactive|failed) ;;
  *) echo "Install refused: unsupported timer activity state: $timer_active" >&2; exit 1 ;;
esac
# A masked or static timer cannot safely be enabled by this installer.
case $timer_enabled in
  masked|static) echo "Install refused: timer is $timer_enabled; manual intervention required" >&2; exit 1 ;;
esac
rollback_on_error() {
  local status=$?
  trap - ERR
  echo "Installation failed (status $status); restoring snapshot $backup_dir" >&2
  if ! bash ./scripts/restore-installed.sh "$backup_dir" /; then
    echo "CRITICAL: file rollback failed; manual recovery required: $backup_dir" >&2
    exit 1
  fi
  if ! systemctl daemon-reload; then
    echo 'CRITICAL: rollback daemon-reload failed; manual recovery required' >&2
    exit 1
  fi
  case $timer_enabled in
    enabled) systemctl enable disk-watch.timer || exit 1 ;;
    enabled-runtime) systemctl disable disk-watch.timer && systemctl enable --runtime disk-watch.timer || exit 1 ;;
    disabled) systemctl disable disk-watch.timer || exit 1 ;;
    *) echo "CRITICAL: unsupported saved enablement state $timer_enabled" >&2; exit 1 ;;
  esac
  case $timer_active in
    active) systemctl start disk-watch.timer || exit 1 ;;
    inactive|failed) systemctl stop disk-watch.timer || exit 1 ;;
    *) echo "CRITICAL: unsupported saved activity state $timer_active" >&2; exit 1 ;;
  esac
  echo 'Rollback applied; inspect service and timer before retrying.' >&2
  exit "$status"
}
trap rollback_on_error ERR
install -m 750 disk-watch.sh disk-watch-health.sh disk-watch-smart.sh /usr/local/sbin/
install -m 644 disk-watch.service disk-watch.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now disk-watch.timer
trap - ERR
# Cursor initialization is deliberately after the rollback boundary: an
# installation failure cannot create or overwrite private state before restore.
# If initialization fails, installed files remain committed and the operator
# must investigate; do not claim a file rollback can undo private state.
if [[ ! -s /var/lib/disk-watch/kernel.cursor ]]; then
  /usr/local/sbin/disk-watch.sh init || {
    echo 'Installed files and timer, but cursor initialization failed; manual attention required' >&2
    exit 1
  }
fi
echo 'Installed. Check: systemctl list-timers disk-watch.timer'
echo 'SMART integration remains configured separately in /etc/smartd.conf.'
