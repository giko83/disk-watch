#!/usr/bin/env bash
# Offline: the monitor reports its own failure (with a repeat interval),
# announces recovery after the next good scan, and sends a daily summary.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/state"
cat > "$TMP/bin/journalctl" <<'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *'-u disk-watch.service'* ]]; then echo 'Missing config: /etc/disk-watch.conf'; exit 0; fi
[[ ! -e $MOCK_DIR/journal-broken ]] || { echo 'journal broken' >&2; exit 1; }
printf '%s\n' 'Oct 24 00:00:00 test kernel: normal' '-- cursor: c1'
MOCK
cat > "$TMP/bin/sendmail" <<'MOCK'
#!/usr/bin/env bash
[[ ! -e $MOCK_DIR/mail-broken ]] || exit 1
n=$(ls "$MOCK_DIR"/mail.* 2>/dev/null | wc -l)
cat > "$MOCK_DIR/mail.$((n+1))"
MOCK
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/logger"
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH" MOCK_DIR="$TMP"
printf 'HOST_LABEL=h1\nTRANSPORT=mail\n' > "$TMP/conf"
dw() { DISK_WATCH_NOW_EPOCH=$1 bash "$SCRIPT" --config "$TMP/conf" --state-dir "$TMP/state" "${@:2}"; }
mails() { ls "$TMP"/mail.* 2>/dev/null | wc -l; }
last_mail() { cat "$TMP/mail.$(mails)"; }

dw 1000 init >/dev/null
dw 1060 scan || fail 'clean scan failed'
[[ $(cat "$TMP/state/last-scan-ok") == 1060 ]] || fail 'last successful scan not recorded'
[[ $(mails) == 0 ]] || fail 'clean scan sent mail'

# The journal breaks: scan fails, systemd would run "failed".
touch "$TMP/journal-broken"
! dw 1120 scan 2>/dev/null || fail 'broken journal scan succeeded'
dw 1121 failed >/dev/null || fail 'failed command errored'
[[ $(mails) == 1 ]] || fail 'failure not notified'
last_mail | grep -F 'DISK WATCH FAILING - h1' >/dev/null || fail 'failure subject'
last_mail | grep -F 'Missing config' >/dev/null || fail 'failure mail lacks service log'
[[ $(stat -c %a "$TMP/state/monitor.failed") == 600 ]] || fail 'marker not private'
# Repeated failures within 6 h are not re-sent; after 6 h they are.
dw 1181 failed >/dev/null; [[ $(mails) == 1 ]] || fail 'failure repeated too early'
dw $((1121 + 6*3600)) failed >/dev/null; [[ $(mails) == 2 ]] || fail 'failure not repeated after interval'
last_mail | grep -F 'Failing since: 1970-01-01T00:18:41Z' >/dev/null || fail 'first failure time not kept'

# Daily report while failing.
dw 30000 daily >/dev/null
last_mail | grep -F 'Disk Watch daily - h1 - FAILING since' >/dev/null || fail 'daily report does not show failure'

# Notification of the failure itself can fail: marker not updated, retried next time.
touch "$TMP/mail-broken"; cp "$TMP/state/monitor.failed" "$TMP/marker.before"
! dw 99999 failed 2>/dev/null || fail 'failed notification reported success'
cmp -s "$TMP/state/monitor.failed" "$TMP/marker.before" || fail 'marker changed after failed notification'
rm "$TMP/mail-broken"

# Journal works again: next scan recovers and says so once.
rm "$TMP/journal-broken"
before=$(mails)
dw 100000 scan || fail 'recovered scan failed'
[[ $(mails) == $((before + 1)) ]] || fail 'recovery not notified'
last_mail | grep -F 'DISK WATCH RECOVERED - h1' >/dev/null || fail 'recovery subject'
[[ ! -e $TMP/state/monitor.failed ]] || fail 'marker not cleared'
dw 100060 scan; [[ $(mails) == $((before + 1)) ]] || fail 'recovery repeated'

# Daily report when healthy, stale, and disabled.
dw 100100 daily >/dev/null
last_mail | grep -F 'Disk Watch daily - h1 - OK' >/dev/null || fail 'healthy daily subject'
last_mail | grep -F 'Last successful kernel scan: 1970-01-02T03:47:40Z' >/dev/null || fail 'daily last scan time'
dw $((100060 + 3600)) daily >/dev/null
last_mail | grep -F 'STALE: no successful scan for 60 minutes' >/dev/null || fail 'stale daily report'
before=$(mails)
echo 'DAILY_REPORT=off' >> "$TMP/conf"
dw 200000 daily | grep -F 'disabled' >/dev/null || fail 'daily off message'
[[ $(mails) == "$before" ]] || fail 'daily sent while disabled'

echo 'PASS: monitor failure notice, repeat interval, recovery and daily summary (offline)'
