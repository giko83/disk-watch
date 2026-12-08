#!/usr/bin/env bash
# Offline alert tests (#26): mocked sendmail; smartctl/journalctl must never run.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/state/health"
for tool in smartctl journalctl; do
  printf '#!/usr/bin/env bash\necho "%s called" >> "%s/forbidden"\nexit 99\n' "$tool" "$TMP" > "$TMP/bin/$tool"
done
cat > "$TMP/bin/sendmail" <<MOCK
#!/usr/bin/env bash
[[ -z \${MOCK_SEND_FAIL:-} ]] || exit 1
n=\$(ls "$TMP"/mail.* 2>/dev/null | wc -l)
cat > "$TMP/mail.\$((n+1))"
MOCK
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH"
cat > "$TMP/conf" <<'CONF'
HOST_LABEL=testhost
TRANSPORT=mail
CONF
H=$'timestamp_utc\tdevice\tid\tmodel\thealth\ttemperature_c\tpower_on_hours\treallocated\tpending\tmedia_errors\tgb_written\twear_percent\tlast_test'
db="$TMP/state/health/snapshots.tsv"
row() { # ts id health temp realloc pending media wear
  printf '%s\t/dev/%s\t%s\tModel X\t%s\t%s\t100\t%s\t%s\t%s\tunavailable\t%s\tunavailable\n' "$1" "$2" "$2" "$3" "$4" "$5" "$6" "$7" "$8"
}
run() { DISK_WATCH_NOW_EPOCH=$1 bash "$SCRIPT" --config "$TMP/conf" --state-dir "$TMP/state" alerts "${@:2}"; }
mails() { ls "$TMP"/mail.* 2>/dev/null | wc -l; }

# No history: nothing evaluated, no state created.
rm -rf "$TMP/empty"
DISK_WATCH_NOW_EPOCH=1000 bash "$SCRIPT" --config "$TMP/conf" --state-dir "$TMP/empty" alerts | grep -e 'No saved SMART snapshots' >/dev/null || fail 'empty history message'
[[ ! -e $TMP/empty ]] || fail 'empty run created state'

# Healthy disk and unknown values: no alerts, no false positives.
{ echo "$H"; row 2026-11-01T00:00:00Z A passed 35 0 0 0 10; row 2026-11-01T00:00:00Z U unavailable unavailable unavailable unavailable unavailable unavailable; } > "$db"
run 1000 | grep -e 'No new alert events' >/dev/null || fail 'healthy/unknown disks alerted'
[[ $(mails) -eq 0 ]] || fail 'mail sent for healthy disks'

# New warning (temperature) and critical (pending growth baseline) events.
{ echo "$H"; row 2026-11-01T00:00:00Z A passed 35 2 0 0 10; row 2026-11-02T00:00:00Z A passed 58 3 25 0 10; } > "$db"
run 2000 > "$TMP/out"
grep -Fq '[NEW] WARN /dev/A (A, Model X): TEMP=58' "$TMP/out" || { cat "$TMP/out"; fail 'new temp warning'; }
grep -Fq '[NEW] CRIT /dev/A (A, Model X): PENDING=25' "$TMP/out" || fail 'new pending critical'
grep -Fq '[NEW] WARN /dev/A (A, Model X): REALLOCATED=3 (baseline 2)' "$TMP/out" || fail 'reallocated growth warning'
[[ $(mails) -eq 1 ]] || fail 'expected one aggregated mail'
grep -Fq 'not a live scan' "$TMP"/mail.1 || fail 'mail lacks snapshot disclaimer'
[[ $(stat -c %a "$TMP/state/alerts.state") == 600 ]] || fail 'state mode'

# Deduplicated within cooldown (warn 24h), no mail.
run 3000 | grep -e 'No new alert events' >/dev/null || fail 'warning repeated within cooldown'
[[ $(mails) -eq 1 ]] || fail 'duplicate mail inside cooldown'
# Critical is not silenced forever: repeats after 6h while warn stays quiet.
run $((2000 + 6*3600)) > "$TMP/out"
grep -Fq '[REPEAT] CRIT' "$TMP/out" && ! grep -Fq '[REPEAT] WARN' "$TMP/out" || { cat "$TMP/out"; fail 'critical repeat after 6h only'; }
# Warn repeats after 24h.
run $((2000 + 6*3600 + 24*3600)) | grep -Fe '[REPEAT] WARN' >/dev/null || fail 'warning repeat after cooldown'

# Dry run neither sends nor saves.
cp "$TMP/state/alerts.state" "$TMP/state.before"; before=$(mails)
run $((2000 + 100*3600)) --dry-run | grep -e 'Dry run' >/dev/null || fail 'dry run output'
cmp -s "$TMP/state/alerts.state" "$TMP/state.before" && [[ $(mails) -eq $before ]] || fail 'dry run changed state or sent mail'

# Escalation and recovery.
{ echo "$H"; row 2026-11-01T00:00:00Z A passed 35 2 0 0 10; row 2026-11-03T00:00:00Z A passed 70 2 25 0 10; } > "$db"
run 900000 | grep -Fe '[ESCALATED] CRIT /dev/A (A, Model X): TEMP=70' >/dev/null || fail 'escalation'
{ echo "$H"; row 2026-11-01T00:00:00Z A passed 35 2 0 0 10; row 2026-11-04T00:00:00Z A passed 36 2 0 0 10; } > "$db"
run 900100 > "$TMP/out"
grep -Fq '[RECOVERED] OK /dev/A (A, Model X): TEMP=36' "$TMP/out" || { cat "$TMP/out"; fail 'temperature recovery'; }
grep -Fq '[RECOVERED] OK /dev/A (A, Model X): PENDING=0' "$TMP/out" || fail 'pending recovery'
run 900200 | grep -e 'No new alert events' >/dev/null || fail 'recovery repeated'
! grep -q . "$TMP/state/alerts.state" || fail 'state not cleared after recovery'

# Health failed is critical; unknown later value keeps existing alert state.
{ echo "$H"; row 2026-11-05T00:00:00Z B failed 30 0 0 0 10; } > "$db"
run 1000000 | grep -Fe '[NEW] CRIT /dev/B (B, Model X): health FAILED' >/dev/null || fail 'failed health'
{ echo "$H"; row 2026-11-06T00:00:00Z B unavailable unavailable unavailable unavailable unavailable unavailable; } > "$db"
run 1000100 | grep -e 'No new alert events' >/dev/null || fail 'unknown cleared or raised alert'
grep -q 'B:health' "$TMP/state/alerts.state" || fail 'unknown data cleared alert state'

# Configurable thresholds, per-device overrides and "off".
cat >> "$TMP/conf" <<'CONF'
ALERT_TEMP_WARN=60
ALERT_PENDING_CRIT=off
ALERT_DEVICE_THRESHOLDS["C:TEMP_WARN"]=40
CONF
rm -f "$TMP/state/alerts.state"
{ echo "$H"; row 2026-11-07T00:00:00Z C passed 45 0 0 0 10; row 2026-11-07T00:00:00Z D passed 45 0 30 0 10; } > "$db"
run 2000000 --dry-run > "$TMP/out"
grep -Fq '/dev/C (C, Model X): TEMP=45' "$TMP/out" || fail 'per-device override'
grep -Fq 'TEMP=45' "$TMP/out" && [[ $(grep -c 'TEMP=45' "$TMP/out") -eq 1 ]] || fail 'global override ignored'
grep -Fq '[NEW] WARN /dev/D (D, Model X): PENDING=30' "$TMP/out" || fail 'off disables critical'
echo 'ALERT_TEMP_WARN=abc' >> "$TMP/conf"
! run 2000000 --dry-run >/dev/null 2>"$TMP/err" || fail 'invalid threshold accepted'
grep -q 'Invalid alert threshold' "$TMP/err" || fail 'invalid threshold message'
sed -i '$d' "$TMP/conf"

# Notification failure keeps state so the event is retried.
rm -f "$TMP/state/alerts.state"; before=$(mails)
! MOCK_SEND_FAIL=1 run 3000000 >/dev/null 2>&1 || fail 'failed notification reported success'
[[ ! -e $TMP/state/alerts.state ]] || fail 'state saved after failed notification'
run 3000001 | grep -Fe '[NEW]' >/dev/null || fail 'event not retried'

# A concurrent run holding the lock: no mail and no state change.
rm -f "$TMP/state/alerts.state"; before=$(mails)
exec 7>"$TMP/state/alerts.lock"; flock -n 7 || fail 'test could not take alerts lock'
run 4000000 >/dev/null 2>"$TMP/err" || fail 'locked run failed'
exec 7>&-
grep -q 'Another alerts run is active' "$TMP/err" || fail 'lock contention not reported'
[[ $(mails) -eq $before && ! -e $TMP/state/alerts.state ]] || fail 'locked run sent mail or wrote state'
# Dry run never takes the lock or creates it.
rm -f "$TMP/state/alerts.lock"; run 4000001 --dry-run >/dev/null
[[ ! -e $TMP/state/alerts.lock ]] || fail 'dry run created lock'

# Growth window (#106): old growth outside the window does not alert, recent growth does.
# 2026-11-01 = 1793491200. Reallocated 0 -> 30 long ago, then stable at 30.
{ echo "$H"; row 2026-01-01T00:00:00Z W passed 30 0 0 0 10; row 2026-10-01T00:00:00Z W passed 30 30 0 0 10; row 2026-11-01T00:00:00Z W passed 30 30 0 0 10; } > "$db"
rm -f "$TMP/state/alerts.state"
run 1793491200 --dry-run | grep -Fq 'REALLOCATED=30 (baseline 0)' || fail 'whole-history baseline changed'
printf 'ALERT_GROWTH_WINDOW_DAYS=30\n' >> "$TMP/conf"
run 1793491200 --dry-run | grep -Fq 'No new alert events' || fail 'growth before the window alerted'
{ echo "$H"; row 2026-01-01T00:00:00Z W passed 30 0 0 0 10; row 2026-09-30T00:00:00Z W passed 30 30 0 0 10; row 2026-10-20T00:00:00Z W passed 30 31 0 0 10; row 2026-11-01T00:00:00Z W passed 30 35 0 0 10; } > "$db"
run 1793491200 --dry-run | grep -Fq 'REALLOCATED=35 (baseline 30, 30d window)' || fail 'growth inside the window not reported against window baseline'
printf 'ALERT_GROWTH_WINDOW_DAYS=month\n' >> "$TMP/conf"
! run 1793491200 --dry-run >/dev/null 2>&1 || fail 'invalid window accepted'
sed -i '/ALERT_GROWTH_WINDOW_DAYS/d' "$TMP/conf"

# Never probes hardware; --dry-run only valid for alerts.
[[ ! -e $TMP/forbidden ]] || fail 'alerts invoked smartctl/journalctl'
! bash "$SCRIPT" --config "$TMP/conf" --dry-run scan >/dev/null 2>&1 || fail '--dry-run accepted outside alerts'
echo 'PASS: alert thresholds, growth baselines and windows, cooldown, escalation, recovery, overrides and retry (offline)'
