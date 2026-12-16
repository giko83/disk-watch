#!/usr/bin/env bash
# Run as root from a local Git checkout. Existing configs and journal cursor are preserved.
# Normally called by update.sh; see docs/operations.md.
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
  for file in install.sh disk-watch.sh disk-watch-health.sh disk-watch-selftest.sh disk-watch-devices.sh disk-watch-quality.sh disk-watch-smart.sh update.sh disk-watch.service disk-watch.timer disk-watch-failure.service disk-watch-daily.service disk-watch-daily.timer disk-watch-selftest.service disk-watch-selftest.timer scripts/check-config.sh; do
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

  (bash -n disk-watch.sh && bash -n disk-watch-health.sh && bash -n disk-watch-selftest.sh && bash -n disk-watch-devices.sh && bash -n disk-watch-quality.sh && bash -n install.sh && bash -n update.sh &&
   bash -n scripts/check-config.sh) || {
    echo 'Preflight failed: invalid Bash syntax' >&2
    return 1
  }
  sh -n disk-watch-smart.sh || {
    echo 'Preflight failed: invalid SMART adapter syntax' >&2
    return 1
  }

  # Core runtime and deployment tools only. curl/sendmail/smartctl are optional
  # and depend on the selected notification and SMART integrations.
  for cmd in bash sh install systemctl journalctl flock grep sed tail cut wc mv mkdir chmod hostname cp mktemp dirname date stat awk sort; do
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
  grep -Fxq 'OnFailure=disk-watch-failure.service' disk-watch.service || {
    echo 'Preflight failed: disk-watch.service does not report its own failures' >&2
    return 1
  }
  grep -Fxq 'ExecStart=/usr/local/sbin/disk-watch.sh failed' disk-watch-failure.service &&
    grep -Fxq 'ExecStart=/usr/local/sbin/disk-watch.sh daily' disk-watch-daily.service &&
    grep -Fxq 'Unit=disk-watch-daily.service' disk-watch-daily.timer &&
    grep -Fxq 'ExecStart=/usr/local/sbin/disk-watch.sh smart-test run-scheduled' disk-watch-selftest.service &&
    grep -Fxq 'Unit=disk-watch-selftest.service' disk-watch-selftest.timer || {
    echo 'Preflight failed: failure/daily/self-test units do not match the installed monitor' >&2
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

# Rollback is done by installing a previous Git commit (update.sh --rollback),
# so no copy of the replaced files is kept here.
install -m 750 disk-watch.sh disk-watch-health.sh disk-watch-selftest.sh disk-watch-devices.sh disk-watch-quality.sh disk-watch-smart.sh /usr/local/sbin/
install -m 644 disk-watch.service disk-watch.timer disk-watch-failure.service \
  disk-watch-daily.service disk-watch-daily.timer \
  disk-watch-selftest.service disk-watch-selftest.timer /etc/systemd/system/
systemctl daemon-reload
if [[ ! -s /var/lib/disk-watch/kernel.cursor ]]; then
  /usr/local/sbin/disk-watch.sh init
fi
systemctl enable --now disk-watch.timer disk-watch-daily.timer disk-watch-selftest.timer
echo "Installed. Check: systemctl list-timers 'disk-watch*'"
echo 'SMART integration remains configured separately in /etc/smartd.conf.'
