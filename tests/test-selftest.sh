#!/usr/bin/env bash
# Offline tests for on-demand SMART self-tests (#19): smartctl is mocked, no real test starts.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin"
# The mock logs every call and prints the fixture named by SMART_FIXTURE for probes.
cat > "$TMP/bin/smartctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SMART_CALL_LOG"
case $1 in
  -t) echo "Testing has begun."; exit "${SMART_START_EXIT:-0}" ;;
  *) cat "$SMART_FIXTURE"; exit "${SMART_PROBE_EXIT:-0}" ;;
esac
MOCK
chmod +x "$TMP/bin/smartctl"
export PATH="$TMP/bin:$PATH" SMART_CALL_LOG="$TMP/calls" DISK_WATCH_STATE_DIR="$TMP/state"
unset DISK_WATCH_CONFIG
conf="$TMP/conf"
printf 'TG_BOT_TOKEN=123456:SECRET-TOKEN-VALUE\n' > "$conf"
: > "$TMP/calls"
calls() { wc -l < "$TMP/calls"; }
starts() { grep -c '^-t ' "$TMP/calls" || true; }
run() { bash "$SCRIPT" --config "$conf" smart-test start "$@" >"$TMP/out" 2>"$TMP/err"; }

cat > "$TMP/ata" <<'FIX'
Device Model:     WDC WD40EFRX-68N32N0
Serial Number:    WD-WCC7K0000001
LU WWN Device Id: 5 0014ee 2b0000001
SATA Version is:  SATA 3.1, 6.0 Gb/s
SMART support is: Enabled
Self-test execution status:      (   0)	The previous self-test routine completed
					without error or no self-test has ever
					been run.
Offline data collection
capabilities: 			 (0x7b) SMART execute Offline immediate.
					Offline surface scan supported.
					Self-test supported.
Short self-test routine
recommended polling time: 	 (   2) minutes.
Extended self-test routine
recommended polling time: 	 ( 465) minutes.
FIX
cat > "$TMP/nvme" <<'FIX'
Model Number:                       Samsung SSD 980 1TB
Serial Number:                      S64ANS0T000001
NVMe Version:                       1.4
Optional Admin Commands (0x0017):   Security Format Frmw_DL Self_Test
FIX
export SMART_FIXTURE="$TMP/ata"

# Argument safety: nothing but short/long, explicit /dev path and --wake-ok; no smartctl before that.
for bad in 'offline' 'select,0-100' 'conveyance' ''; do
  rc=0; run --device /dev/sda --type "$bad" --wake-ok --yes || rc=$?
  [[ $rc -eq 2 ]] || fail "type '$bad' accepted"
done
rc=0; run --device sda --type short --wake-ok || rc=$?; [[ $rc -eq 2 ]] || fail 'relative device accepted'
rc=0; run --device /dev/../etc/passwd --type short --wake-ok || rc=$?; [[ $rc -eq 2 ]] || fail 'traversal accepted'
rc=0; run --device /dev/sda --type short || rc=$?
[[ $rc -eq 2 ]] && grep -Fq 'needs --wake-ok' "$TMP/err" || fail 'missing --wake-ok not refused'
[[ $(calls) -eq 0 ]] || fail 'smartctl called before arguments were validated'

# Preview: shows ID, type, duration and wake risk; starts nothing.
run --device /dev/sda --type long --wake-ok || { cat "$TMP/err"; fail 'preview failed'; }
grep -Fq 'ID:       WD-WCC7K0000001 (WDC WD40EFRX-68N32N0)' "$TMP/out" || fail 'preview lacks ID'
grep -Fq 'Test:     long' "$TMP/out" || fail 'preview lacks type'
grep -Fq 'about 465 minutes' "$TMP/out" || fail 'preview lacks drive duration'
grep -Fq 'may wake' "$TMP/err" && grep -Fq 'stays awake' "$TMP/out" || fail 'preview lacks wake risk'
grep -Fq 'Nothing started' "$TMP/out" || fail 'preview did not say nothing started'
[[ $(starts) -eq 0 ]] || fail 'preview started a test'
[[ ! -e $TMP/state/selftest/log.tsv ]] || fail 'preview wrote the log'

# Start with --yes: exactly one smartctl -t short and one log row keyed by serial.
run --device /dev/sda --type short --wake-ok --yes || { cat "$TMP/err"; fail 'start failed'; }
grep -Fxq -- '-t short -- /dev/sda' "$TMP/calls" || fail 'unexpected start command'
[[ $(starts) -eq 1 ]] || fail 'start count'
awk -F '\t' 'NR==2 && $3=="WD-WCC7K0000001" && $5=="short" && $6=="started" && $7=="expected_minutes=2" {ok=1} END {exit !ok}' "$TMP/state/selftest/log.tsv" || fail 'log row'
[[ $(stat -c %a "$TMP/state/selftest/log.tsv") == 600 ]] || fail 'log not private'
grep -Fq 'SECRET-TOKEN-VALUE' "$TMP/out" "$TMP/err" && fail 'config secret leaked'

# NVMe with Self_Test support works; duration is honestly unavailable.
SMART_FIXTURE="$TMP/nvme" run --device /dev/nvme0 --type short --wake-ok --yes || { cat "$TMP/err"; fail 'nvme start'; }
grep -Fq 'not reported by the drive' "$TMP/out" || fail 'nvme duration'
[[ $(starts) -eq 2 ]] || fail 'nvme start count'

# Refusals: each happens after the probe and never starts a test.
refuse() { # fixture expected-message
  local rc=0 before; before=$(starts)
  SMART_FIXTURE=$1 run --device /dev/sdb --type short --wake-ok --yes || rc=$?
  [[ $rc -ne 0 ]] && grep -Fq "$2" "$TMP/err" || { cat "$TMP/err"; fail "not refused: $2"; }
  [[ $(starts) -eq $before ]] || fail "test started despite: $2"
}
grep -v 'Self-test supported' "$TMP/ata" > "$TMP/f1"; refuse "$TMP/f1" 'does not report ata self-test support'
sed 's/ Self_Test//' "$TMP/nvme" > "$TMP/f2"; refuse "$TMP/f2" 'does not report nvme self-test support'
grep -Ev '^(Serial Number|LU WWN)' "$TMP/ata" > "$TMP/f3"; refuse "$TMP/f3" 'no reliable serial or WWN'
sed 's/^Serial Number:.*/Serial Number: 000000000000/' "$TMP/ata" | grep -v '^LU WWN' > "$TMP/f4"; refuse "$TMP/f4" 'no reliable serial or WWN'
printf 'Product: USB Bridge\nSerial number: 1234ABCD\n' > "$TMP/f5"; refuse "$TMP/f5" 'not recognised as ATA/SATA or NVMe'
sed 's/^SMART support is:.*/SMART support is: Disabled/' "$TMP/ata" > "$TMP/f6"; refuse "$TMP/f6" 'SMART is disabled'
sed 's/(   0)\tThe previous self-test routine completed/( 249)\tSelf-test routine in progress.../' "$TMP/ata" > "$TMP/f7"; refuse "$TMP/f7" 'already in progress'
printf 'Self-test status: Short self-test in progress (5%% completed)\n' | cat "$TMP/nvme" - > "$TMP/f8"; refuse "$TMP/f8" 'already in progress'
SMART_PROBE_EXIT=2 refuse "$TMP/ata" 'Cannot identify'

# A failed start is reported and logged, not hidden.
rc=0; SMART_START_EXIT=4 run --device /dev/sda --type long --wake-ok --yes || rc=$?
[[ $rc -eq 1 ]] && grep -Fq 'could not start' "$TMP/err" || fail 'failed start not reported'
tail -n 1 "$TMP/state/selftest/log.tsv" | grep -Fq $'long\tstart_failed' || fail 'failed start not logged'

# Wake policy: never-wake (by path or saved serial) refuses before any smartctl call.
n=$(calls)
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sda"]=never-wake'; } > "$conf.nw"
rc=0; bash "$SCRIPT" --config "$conf.nw" smart-test start --device /dev/sda --type short --wake-ok --yes 2>"$TMP/err" || rc=$?
[[ $rc -eq 3 && $(calls) -eq $n ]] && grep -Fq 'no smartctl was run' "$TMP/err" || fail 'never-wake not enforced'
{ cat "$conf"; echo 'WAKE_POLICY_DEFAULT=sometimes'; } > "$conf.bad"
rc=0; bash "$SCRIPT" --config "$conf.bad" smart-test start --device /dev/sda --type short --wake-ok --yes 2>/dev/null || rc=$?
[[ $rc -eq 1 && $(calls) -eq $n ]] || fail 'invalid policy did not fail safe'

# Concurrent command and unsafe storage are refused before smartctl.
exec 8>>"$TMP/state/selftest/.lock"; flock -n 8
rc=0; run --device /dev/sda --type short --wake-ok --yes || rc=$?
[[ $rc -eq 1 && $(calls) -eq $n ]] && grep -Fq 'Another self-test command' "$TMP/err" || fail 'concurrent run not refused'
exec 8>&-
mkdir -p "$TMP/elsewhere" "$TMP/s2"; ln -s "$TMP/elsewhere" "$TMP/s2/selftest"
rc=0; DISK_WATCH_STATE_DIR="$TMP/s2" run --device /dev/sda --type short --wake-ok --yes || rc=$?
[[ $rc -eq 1 && $(calls) -eq $n ]] || fail 'symlinked storage accepted'
echo 'PASS: on-demand SMART self-tests (allowlisted types, preview, capability/identity/in-progress refusals, wake policy, lock, log) with mocked smartctl'
