#!/usr/bin/env bash
# Offline wake-policy tests (#28): mocked smartctl/journalctl, no real device is touched.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin"
cat > "$TMP/bin/smartctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SMART_CALL_LOG"
printf '%s\n' 'Model Number: Sample' 'Serial Number: POLICY-0001' 'SMART overall-health self-assessment test result: PASSED' 'Temperature: 40 Celsius'
MOCK
cat > "$TMP/bin/journalctl" <<'MOCK'
#!/usr/bin/env bash
cat "$JOURNAL_FIXTURE"
MOCK
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH" SMART_CALL_LOG="$TMP/calls" JOURNAL_FIXTURE="$TMP/journal"
: > "$TMP/calls"
ST="$TMP/state"
conf="$TMP/conf"
unset DISK_WATCH_CONFIG
export DISK_WATCH_STATE_DIR="$ST"
refresh() { bash "$SCRIPT" health --refresh "$@" --config "$conf" >/dev/null 2>"$TMP/err"; }
calls() { wc -l < "$TMP/calls"; }
printf 'TG_BOT_TOKEN=123456:SECRET-TOKEN-VALUE\n' > "$conf"

# Backward compatible default: on-demand with --wake-ok.
refresh --device /dev/sdq --wake-ok || { cat "$TMP/err"; fail 'default policy blocked explicit refresh'; }
[[ $(calls) -eq 1 ]] || fail 'default refresh did not probe once'
# Scheduled reads are refused unless allow-scheduled (fail safe).
rc=0; refresh --device /dev/sdq --scheduled || rc=$?
[[ $rc -eq 3 && $(calls) -eq 1 ]] || fail 'scheduled refresh allowed by default'
grep -Fq 'no smartctl was run' "$TMP/err" || fail 'missing refusal explanation'

# never-wake by /dev path, symlink alias and saved ID; no probe, history unchanged.
ln -s /dev/sdq "$TMP/alias"
cksum_before=$(cksum < "$ST/health/snapshots.tsv")
for key in '/dev/sdq' "$TMP/alias" 'POLICY-0001'; do
  printf 'WAKE_POLICY["%s"]=never-wake\n' "$key" > "$conf.policy"
  { cat "$conf"; cat "$conf.policy"; } > "$conf.new"
  mv "$conf.new" "$conf.cur"
  rc=0; bash "$SCRIPT" health --refresh --device /dev/sdq --wake-ok --config "$conf.cur" 2>"$TMP/err" || rc=$?
  [[ $rc -eq 3 ]] || fail "never-wake via $key not enforced (rc=$rc)"
done
[[ $(calls) -eq 1 && $(cksum < "$ST/health/snapshots.tsv") == "$cksum_before" ]] || fail 'refused refresh probed or changed history'
grep -Fq 'SECRET-TOKEN-VALUE' "$TMP/err" && fail 'config secret leaked'
# A different disk is unaffected.
bash "$SCRIPT" health --refresh --device /dev/sdr --wake-ok --config "$conf.cur" >/dev/null 2>&1 || fail 'unrelated disk blocked'
[[ $(calls) -eq 2 ]] || fail 'unrelated disk not probed'
# Cached reads are never blocked.
bash "$SCRIPT" health --config "$conf.cur" >/dev/null || fail 'cached read blocked by policy'

# Strictest matching policy wins; scheduled needs allow-scheduled.
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sdq"]=never-wake'; echo 'WAKE_POLICY["POLICY-0001"]=allow-scheduled'; } > "$conf.cur"
rc=0; bash "$SCRIPT" health --refresh --device /dev/sdq --scheduled --config "$conf.cur" 2>/dev/null || rc=$?
[[ $rc -eq 3 ]] || fail 'conflict did not choose never-wake'
{ cat "$conf"; echo 'WAKE_POLICY_DEFAULT=never-wake'; echo 'WAKE_POLICY["/dev/sdq"]=allow-scheduled'; } > "$conf.cur"
bash "$SCRIPT" health --refresh --device /dev/sdq --scheduled --config "$conf.cur" >/dev/null 2>&1 || fail 'allow-scheduled refused'
n=$(calls); rc=0; bash "$SCRIPT" health --refresh --device /dev/sds --wake-ok --config "$conf.cur" 2>/dev/null || rc=$?
[[ $rc -eq 3 && $(calls) -eq $n ]] || fail 'global never-wake default not applied'
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sdq"]=allow-wake-on-demand'; } > "$conf.cur"
rc=0; bash "$SCRIPT" health --refresh --device /dev/sdq --scheduled --config "$conf.cur" 2>/dev/null || rc=$?
[[ $rc -eq 3 ]] || fail 'on-demand policy allowed scheduled read'

# Fail safe: invalid value, explicit missing config, bad option mixes.
n=$(calls)
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sdq"]=sometimes'; } > "$conf.cur"
rc=0; bash "$SCRIPT" health --refresh --device /dev/sdq --wake-ok --config "$conf.cur" 2>/dev/null || rc=$?
[[ $rc -eq 1 && $(calls) -eq $n ]] || fail 'invalid policy did not fail safe'
rc=0; bash "$SCRIPT" health --refresh --device /dev/sdq --wake-ok --config "$TMP/missing" 2>/dev/null || rc=$?
[[ $rc -eq 1 && $(calls) -eq $n ]] || fail 'missing explicit config did not fail safe'
printf 'false\n' > "$conf.cur"   # config that fails when sourced
rc=0; bash "$SCRIPT" health --refresh --device /dev/sdq --wake-ok --config "$conf.cur" 2>/dev/null || rc=$?
[[ $rc -eq 1 && $(calls) -eq $n ]] || fail 'unevaluable config did not fail safe'
! bash "$SCRIPT" health --refresh --device /dev/sdq --wake-ok --scheduled --config "$conf" 2>/dev/null || fail '--wake-ok and --scheduled accepted together'
! bash "$SCRIPT" health --device /dev/sdq --scheduled --config "$conf" 2>/dev/null || fail '--scheduled without --refresh accepted'

# Per-disk alert overrides (another associative array) must not break policy evaluation.
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sdq"]=never-wake'; echo 'ALERT_DEVICE_THRESHOLDS["POLICY-0001:TEMP_WARN"]=50'; echo 'SELFTEST_SCHEDULE["/dev/sdq"]="short:7"'; } > "$conf.cur"
bash "$SCRIPT" policy --device /dev/sdq --config "$conf.cur" | grep -Fq 'Effective policy for /dev/sdq: never-wake' || fail 'ALERT_DEVICE_THRESHOLDS/SELFTEST_SCHEDULE broke wake policy evaluation'

# policy command and USB-SATA diagnosis from an existing smartd log.
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sdq"]=never-wake'; } > "$conf.cur"
out=$(bash "$SCRIPT" policy --device /dev/sdq --config "$conf.cur")
grep -Fq 'Effective policy for /dev/sdq: never-wake' <<<"$out" || fail 'policy command'
grep -Fq 'SECRET-TOKEN-VALUE' <<<"$out" && fail 'policy output leaked secret'
cat > "$TMP/journal" <<'LOG'
Nov 30 10:00:00 pve smartd[500]: Device: /dev/sdq [SAT], no ATA CHECK POWER STATUS support, ignoring -n Directive
Nov 30 10:00:00 pve smartd[500]: Device: /dev/sdt [SAT], no ATA CHECK POWER STATUS support, ignoring -n Directive
LOG
n=$(calls)
out=$(bash "$SCRIPT" policy --diagnose --config "$conf.cur")
grep -Fq '/dev/sdq: power status UNSUPPORTED' <<<"$out" && grep -Fq 'Effective policy: never-wake' <<<"$out" || fail 'diagnosis of protected disk'
grep -Fq 'WAKE_POLICY["/dev/sdt"]=never-wake' <<<"$out" || fail 'missing recommendation for unprotected disk'
[[ $(calls) -eq $n ]] || fail 'policy diagnosis probed a disk'
! bash "$SCRIPT" policy --refresh --wake-ok --config "$conf.cur" >/dev/null 2>&1 || fail 'policy accepted refresh'
echo 'PASS: wake policies (never-wake, on-demand, scheduled), alias/ID matching, fail-safe config handling and USB-SATA diagnosis (offline mocks)'
