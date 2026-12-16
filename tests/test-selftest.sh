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
if [[ ${SMART_STANDBY:-0} == 1 && $1 == -n ]]; then echo 'Device is in STANDBY mode, exit(2)'; exit 2; fi
case $1 in
  -t) echo "Testing has begun."; exit "${SMART_START_EXIT:-0}" ;;
  *) cat "$SMART_FIXTURE"; exit "${SMART_PROBE_EXIT:-0}" ;;
esac
MOCK
cat > "$TMP/bin/sendmail" <<'MOCK'
#!/usr/bin/env bash
{ cat; echo '----'; } >> "$MAIL_LOG"
MOCK
chmod +x "$TMP/bin/smartctl" "$TMP/bin/sendmail"
export MAIL_LOG="$TMP/mail"
: > "$TMP/mail"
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
SMART Self-test log structure revision number 1
Num  Test_Description    Status                  Remaining  LifeTime(hours)  LBA_of_first_error
# 1  Short offline       Completed without error       00%     12000         -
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
awk -F '\t' 'NR==2 && $3=="WD-WCC7K0000001" && $5=="short" && $6=="started" && $7 ~ /^baseline=[0-9]+ expected_minutes=2$/ {ok=1} END {exit !ok}' "$TMP/state/selftest/log.tsv" || fail 'log row'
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
# ---- #25: status (offline) and check (reconcile from the drive log).
exec 9>&-
n=$(calls)
out=$(bash "$SCRIPT" --config "$conf" smart-test status --device WD-WCC7K0000001)
grep -Fq 'State:   pending' <<<"$out" || fail 'failed start hid the open test'
[[ $(calls) -eq $n ]] || fail 'status contacted a disk'
lastrow() { tail -n 1 "$TMP/state/selftest/log.tsv" | cut -f 6; }
rows() { wc -l < "$TMP/state/selftest/log.tsv"; }
check() { (($#)) || set -- --device WD-WCC7K0000001; bash "$SCRIPT" --config "$conf" smart-test check "$@" >"$TMP/out" 2>"$TMP/err"; }
newtop() { sed "s/^# 1 .*/$1\n# 2  Short offline       Completed without error       00%     12000         -/" "$TMP/ata" > "$TMP/fx"; }
start_ata() { SMART_FIXTURE="$TMP/ata" run --device /dev/sda --type short --wake-ok --yes || { cat "$TMP/err"; fail 'start'; }; }

start_ata
out=$(bash "$SCRIPT" --config "$conf" smart-test status)
grep -Fq 'State:   pending' <<<"$out" || fail 'pending state'
# Running: recorded once, not on every check.
sed 's/(   0)\tThe previous self-test routine completed/( 249)\tSelf-test routine in progress... 90% of test remaining./' "$TMP/ata" > "$TMP/run"
SMART_FIXTURE="$TMP/run" check || { cat "$TMP/err"; fail 'check running'; }
[[ $(lastrow) == running ]] && grep -Fq '90% of test remaining' "$TMP/out" || fail 'running not recorded'
r=$(rows); SMART_FIXTURE="$TMP/run" check; [[ $(rows) -eq $r ]] || fail 'running recorded twice'
# Standby: never woken, nothing recorded.
SMART_STANDBY=1 SMART_FIXTURE="$TMP/run" check; [[ $(rows) -eq $r ]] && grep -Fq 'not woken' "$TMP/out" || fail 'standby handling'
grep -Eq '^-n standby ' "$TMP/calls" || fail 'check did not use -n standby'
# Completed: recorded, no notification with the default SELFTEST_NOTIFY=problems.
newtop '# 1  Short offline       Completed without error       00%     12001         -'
SMART_FIXTURE="$TMP/fx" check
[[ $(lastrow) == completed && ! -s $TMP/mail ]] || fail 'completed result or unexpected notification'
r=$(rows); SMART_FIXTURE="$TMP/fx" check; [[ $(rows) -eq $r ]] && grep -Fq 'No pending' "$TMP/out" || fail 'closed test rechecked'
grep -Fq 'State:   completed' <(bash "$SCRIPT" --config "$conf" smart-test status) || fail 'status after completion'

# Failed: recorded and notified.
cp "$TMP/fx" "$TMP/ata.base"
SMART_FIXTURE="$TMP/ata.base" run --device /dev/sda --type short --wake-ok --yes
newtop '# 1  Short offline       Completed: read failure       90%     12002         1234567'
SMART_FIXTURE="$TMP/fx" check
[[ $(lastrow) == failed ]] && grep -Fq 'SMART SELF-TEST FAILED' "$TMP/mail" || fail 'failure not recorded/notified'
grep -Fq 'SECRET-TOKEN-VALUE' "$TMP/mail" "$TMP/out" && fail 'secret leaked in notification'
# Lost test (not running, no new log entry): aborted and notified.
: > "$TMP/mail"; start_ata
SMART_FIXTURE="$TMP/ata" check
[[ $(lastrow) == aborted ]] && grep -Fq 'SMART SELF-TEST ABORTED' "$TMP/mail" || fail 'lost test not reported as aborted'
# Aborted by host in the log.
: > "$TMP/mail"; start_ata
newtop '# 1  Short offline       Aborted by host               90%     12003         -'
SMART_FIXTURE="$TMP/fx" check; [[ $(lastrow) == aborted && -s $TMP/mail ]] || fail 'host abort'
# A new entry identical to the baseline is still recognised (it shifts the old one down).
start_ata
sed 's/^# 1 \(.*\)/# 1 \1\n# 2 \1/' "$TMP/ata" > "$TMP/fx"
SMART_FIXTURE="$TMP/fx" check; [[ $(lastrow) == completed ]] || fail 'identical new entry missed'

# The path now shows another disk: unavailable, kept open, never attributed.
start_ata
: > "$TMP/mail"
sed 's/WD-WCC7K0000001/WD-OTHERDISK0002/' "$TMP/ata" > "$TMP/other"
SMART_FIXTURE="$TMP/other" check
[[ $(lastrow) == unavailable && ! -s $TMP/mail ]] && grep -Fq 'not taken from another disk' "$TMP/out" || fail 'other disk attributed'
grep -c $'\tWD-OTHERDISK0002\t' "$TMP/state/selftest/log.tsv" >/dev/null && fail 'other disk got a row'
r=$(rows); SMART_FIXTURE="$TMP/other" check; [[ $(rows) -eq $r ]] || fail 'repeated unavailable recorded'
newtop '# 1  Short offline       Completed without error       00%     12004         -'
SMART_FIXTURE="$TMP/fx" check; [[ $(lastrow) == completed ]] || fail 'unavailable test not reconciled later'

# never-wake on check: no smartctl call, kept open.
start_ata; n=$(calls)
bash "$SCRIPT" --config "$conf.nw" smart-test check --device /dev/sda >"$TMP/out" 2>&1
[[ $(calls) -eq $n && $(lastrow) == unavailable ]] || fail 'check contacted a never-wake disk'
# SELFTEST_NOTIFY=all also reports success; =off silences failures; invalid fails.
: > "$TMP/mail"; { cat "$conf"; echo 'SELFTEST_NOTIFY=all'; echo 'HOST_LABEL=nas1'; } > "$conf.all"
newtop '# 1  Short offline       Completed without error       00%     12005         -'
SMART_FIXTURE="$TMP/fx" bash "$SCRIPT" --config "$conf.all" smart-test check --device /dev/sda >/dev/null
grep -Fq 'SMART SELF-TEST COMPLETED - nas1 - WD-WCC7K0000001' "$TMP/mail" || fail 'SELFTEST_NOTIFY=all'
start_ata; : > "$TMP/mail"; { cat "$conf"; echo 'SELFTEST_NOTIFY=off'; } > "$conf.off"
SMART_FIXTURE="$TMP/ata" bash "$SCRIPT" --config "$conf.off" smart-test check --device /dev/sda >/dev/null
[[ $(lastrow) == aborted && ! -s $TMP/mail ]] || fail 'SELFTEST_NOTIFY=off'
{ cat "$conf"; echo 'SELFTEST_NOTIFY=loud'; } > "$conf.inv"; start_ata
! bash "$SCRIPT" --config "$conf.inv" smart-test check --device /dev/sda >/dev/null 2>&1 || fail 'invalid SELFTEST_NOTIFY accepted'

# NVMe log format.
printf 'Self-test Log (NVMe Log 0x06)\nSelf-test status: No self-test in progress\nNum  Test_Description  Status                       Power_on_Hours  Failing_LBA  NSID Seg SCT Code\n 0   Short             Completed without error               1234            -     -   -   -    -\n' | cat "$TMP/nvme" - > "$TMP/nvme.base"
SMART_FIXTURE="$TMP/nvme.base" run --device /dev/nvme0 --type short --wake-ok --yes
sed 's/^ 0   Short.*/ 0   Short             Aborted: Controller Reset             1235            -     -   -   -    -/' "$TMP/nvme.base" > "$TMP/fx"
SMART_FIXTURE="$TMP/fx" check --device S64ANS0T000001
[[ $(lastrow) == aborted ]] || fail 'nvme result'
! bash "$SCRIPT" smart-test status --type short >/dev/null 2>&1 || fail 'status accepted --type'
# ---- #20: run-scheduled (disabled by default, allow-scheduled only, hours, due, no overlap).
export TZ=UTC
S3="$TMP/s3"
sched() { DISK_WATCH_STATE_DIR="$S3" DISK_WATCH_NOW_EPOCH=$1 bash "$SCRIPT" --config "$2" smart-test run-scheduled >"$TMP/out" 2>"$TMP/err"; }
slog() { cat "$S3/selftest/log.tsv" 2>/dev/null || true; }
day=86400 t0=1796004000   # 2026-12-01T03:00:00Z, inside the default 2-6 window
n=$(calls)
sched $t0 "$conf" || fail 'default run-scheduled failed'
grep -Fq 'SELFTEST_SCHEDULE is empty' "$TMP/out" && [[ $(calls) -eq $n ]] || fail 'empty schedule did something'
{ cat "$conf"; echo 'SELFTEST_SCHEDULE["/dev/null"]="short:7 long:30"'; } > "$conf.s1"
sched $t0 "$conf.s1"; [[ $(calls) -eq $n ]] && grep -Fq 'wake policy is allow-wake-on-demand' "$TMP/err" || fail 'scheduled start without allow-scheduled'
{ cat "$conf.s1"; echo 'WAKE_POLICY["/dev/null"]=allow-scheduled'; } > "$conf.s2"
sched $((t0 + 8*3600)) "$conf.s2"; [[ $(calls) -eq $n ]] && grep -Fq 'Outside SELFTEST_HOURS' "$TMP/out" || fail 'hours window ignored'
# First run: the long test (it covers the short one).
SMART_FIXTURE="$TMP/ata" sched $t0 "$conf.s2" || { cat "$TMP/err"; fail 'scheduled run'; }
grep -Fxq -- '-t long -- /dev/null' "$TMP/calls" || fail 'long not started first'
[[ $(slog | grep -c $'\tstarted\t') -eq 1 ]] || fail 'scheduled start count'
# While open: nothing new, even when due.
n=$(calls); SMART_STANDBY=1 sched $((t0 + day)) "$conf.s2"
[[ $(grep -c '^-t ' "$TMP/calls") -eq $(starts) && $(slog | grep -c $'\tstarted\t') -eq 1 ]] && grep -Fq 'still open' "$TMP/out" || fail 'started while a test was open'
# Completed (via the check inside run-scheduled), then short is not due before 7 days after the long one.
sed 's/^# 1 .*/# 1  Extended offline    Completed without error       00%     12010         -/' "$TMP/ata" > "$TMP/done"
SMART_FIXTURE="$TMP/done" sched $((t0 + day)) "$conf.s2"
slog | tail -n 1 | grep -Fq $'\tcompleted\t' || fail 'run-scheduled did not check results'
SMART_FIXTURE="$TMP/done" sched $((t0 + 3*day)) "$conf.s2"; grep -Fq 'no self-test due' "$TMP/out" || fail 'short due too early'
SMART_FIXTURE="$TMP/done" sched $((t0 + 8*day)) "$conf.s2"
tail -n 1 "$TMP/calls" | grep -Fxq -- '-t short -- /dev/null' || fail 'short not started when due'
# A refusal after probing is logged so the disk is not probed again within a day.
SMART_FIXTURE="$TMP/done" bash "$SCRIPT" --config "$conf" --state-dir "$S3" smart-test check --device /dev/null >/dev/null 2>&1 || true
{ cat "$conf"; echo 'WAKE_POLICY["/dev/null"]=allow-scheduled'; echo 'SELFTEST_SCHEDULE["/dev/null"]="long:1"'; } > "$conf.s3"
S3="$TMP/s4"
SMART_FIXTURE="$TMP/f1" sched $t0 "$conf.s3"
slog | tail -n 1 | grep -Fq $'\tstart_failed\trefused by checks' || fail 'scheduled refusal not logged'
n=$(calls); SMART_FIXTURE="$TMP/f1" sched $((t0 + 3600)) "$conf.s3"
[[ $(calls) -eq $n ]] || fail 'refused disk probed again within a day'
SMART_FIXTURE="$TMP/ata" sched $((t0 + day)) "$conf.s3"; tail -n 1 "$TMP/calls" | grep -Fxq -- '-t long -- /dev/null' || fail 'retry after a day'
# Invalid schedule/hours and missing device are safe.
{ cat "$conf"; echo 'WAKE_POLICY["/dev/null"]=allow-scheduled'; echo 'SELFTEST_SCHEDULE["/dev/null"]="weekly"'; } > "$conf.bad1"
S3="$TMP/s6"; n=$(calls); sched $t0 "$conf.bad1"; [[ $(calls) -eq $n ]] && grep -Fq 'Invalid SELFTEST_SCHEDULE' "$TMP/err" || fail 'invalid schedule'
{ cat "$conf.s2"; echo 'SELFTEST_HOURS=25-3'; } > "$conf.bad2"
! sched $t0 "$conf.bad2" || fail 'invalid hours accepted'
{ cat "$conf"; echo 'WAKE_POLICY_DEFAULT=allow-scheduled'; echo 'SELFTEST_SCHEDULE["/dev/disk/by-id/missing-disk"]="short:1"'; } > "$conf.miss"
n=$(calls); S3="$TMP/s5"; sched $t0 "$conf.miss"; [[ $(calls) -eq $n ]] && grep -Fq 'not present' "$TMP/out" || fail 'missing device not skipped'
! bash "$SCRIPT" smart-test start --device /dev/sda --type short --scheduled --yes >/dev/null 2>&1 || fail '--scheduled with --yes accepted'
grep -Fq 'SECRET-TOKEN-VALUE' "$TMP/out" "$TMP/err" && fail 'secret leaked by run-scheduled'
# ---- #21: export and explicit retention of the self-test log.
L="$TMP/state/selftest/log.tsv"
n=$(calls)
[[ $(bash "$SCRIPT" smart-test history | wc -l) -eq $(wc -l < "$L") ]] || fail 'tsv history'
bash "$SCRIPT" smart-test history --format jsonl --device S64ANS0T000001 > "$TMP/j"
[[ -s $TMP/j ]] && ! grep -v '"id":"S64ANS0T000001"' "$TMP/j" | grep -q . || fail 'jsonl filter'
bash "$SCRIPT" smart-test history --format csv | head -n 1 | grep -Fxq 'timestamp_utc,device,id,model,type,event,detail' || fail 'csv header'
[[ $(calls) -eq $n ]] || fail 'history contacted a disk'
! bash "$SCRIPT" smart-test status --format csv >/dev/null 2>&1 || fail '--format accepted outside history'
! bash "$SCRIPT" smart-test prune >/dev/null 2>&1 || fail 'prune without N accepted'
# Leave one test open, then prune to 1 row per disk: the open test keeps its start row.
start_ata
before=$(cksum < "$L")
bash "$SCRIPT" smart-test prune --retain-per-disk 1 >"$TMP/out" || fail 'prune failed'
[[ $(cksum < "$L") != "$before" && $(stat -c %a "$L") == 600 ]] || fail 'prune did not rewrite privately'
[[ $(awk -F '\t' 'NR>1 && $3=="WD-WCC7K0000001"' "$L" | wc -l) -eq 1 ]] || fail 'prune kept too many rows'
grep -Fq 'State:   pending' <(bash "$SCRIPT" smart-test status --device WD-WCC7K0000001) || fail 'prune lost the open test'
SMART_FIXTURE="$TMP/run" check; SMART_FIXTURE="$TMP/run" bash "$SCRIPT" smart-test prune --retain-per-disk 1 >/dev/null
grep -Fq 'State:   running' <(bash "$SCRIPT" smart-test status --device WD-WCC7K0000001) || fail 'prune broke a running test'
head -n 1 "$L" | grep -Fxq $'timestamp_utc\tdevice\tid\tmodel\ttype\tevent\tdetail' || fail 'prune lost header'
# ---- #113: scheduled SMART readings in run-scheduled, with the #106 counters.
{ cat "$TMP/ata"; cat <<'ATTR'
SMART overall-health self-assessment test result: PASSED
ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE
  5 Reallocated_Sector_Ct   0x0033   200   200   140    Pre-fail  Always       -       4
  9 Power_On_Hours          0x0032   070   070   000    Old_age   Always       -       22000
 12 Power_Cycle_Count       0x0032   100   100   000    Old_age   Always       -       55
187 Reported_Uncorrect      0x0032   097   097   000    Old_age   Always       -       3
188 Command_Timeout         0x0032   100   099   000    Old_age   Always       -       0 0 0
197 Current_Pending_Sector  0x0032   200   200   000    Old_age   Always       -       2
198 Offline_Uncorrectable   0x0030   100   253   000    Old_age   Offline      -       1
199 UDMA_CRC_Error_Count    0x0032   200   200   000    Old_age   Always       -       7
ATTR
} > "$TMP/attr"
S7="$TMP/s7" CT="$TMP/s7/health/counters.tsv"
rsched() { DISK_WATCH_STATE_DIR="$S7" DISK_WATCH_NOW_EPOCH=$1 bash "$SCRIPT" --config "$2" smart-test run-scheduled >"$TMP/out" 2>"$TMP/err"; }
n=$(calls)
{ cat "$conf"; echo 'SMART_READINGS["/dev/null"]=24'; } > "$conf.r1"
SMART_FIXTURE="$TMP/attr" rsched $t0 "$conf.r1"
[[ $(calls) -eq $n && ! -e $CT ]] && grep -Fq 'not allow-scheduled' "$TMP/err" || fail 'scheduled reading without allow-scheduled'
{ cat "$conf.r1"; echo 'WAKE_POLICY["/dev/null"]=allow-scheduled'; } > "$conf.r2"
: > "$TMP/mail"
SMART_FIXTURE="$TMP/attr" rsched $((t0 + 10*3600)) "$conf.r2" || { cat "$TMP/err"; fail 'scheduled reading run'; }
grep -Fq 'SMART reading saved' "$TMP/out" || { cat "$TMP/out" "$TMP/err"; fail 'reading not saved'; }
tail -n 1 "$TMP/calls" | grep -Fxq -- '-n standby -a -- /dev/null' || fail 'scheduled reading did not use -n standby'
awk -F '\t' 'NR==2 && $2=="WD-WCC7K0000001" && $5==22000 && $6==55 && $7==4 && $8==3 && $9==0 && $10==2 && $11==1 && $12==7 {ok=1} END {exit !ok}' "$CT" || { cat "$CT"; fail 'counters row'; }
grep -Fq 'DISK ALERT' "$TMP/mail" || fail 'alerts not run after a scheduled reading'
# Not due within the interval; a disk in standby is not woken and nothing is saved.
n=$(calls); SMART_FIXTURE="$TMP/attr" rsched $((t0 + 11*3600)) "$conf.r2"
[[ $(calls) -eq $n ]] && grep -Fq 'SMART reading not due' "$TMP/out" || fail 'reading taken before due'
SMART_STANDBY=1 SMART_FIXTURE="$TMP/attr" rsched $((t0 + 35*3600)) "$conf.r2"
grep -Fq 'in standby, not woken' "$TMP/out" && [[ $(wc -l < "$CT") -eq 2 ]] || fail 'standby disk read or saved'
SMART_FIXTURE="$TMP/attr" rsched $((t0 + 36*3600)) "$conf.r2"; [[ $(wc -l < "$CT") -eq 3 ]] || fail 'reading after standby'
DISK_WATCH_STATE_DIR="$S7" DISK_WATCH_NOW_EPOCH=$((t0 + 36*3600)) bash "$SCRIPT" --config "$conf" quality --device WD-WCC7K0000001 | grep -Fq 'Risk score:' || fail 'quality on scheduled readings'
{ cat "$conf"; echo 'WAKE_POLICY_DEFAULT=allow-scheduled'; echo 'SMART_READINGS["/dev/sda"]=24'; echo 'SMART_READINGS["/dev/disk/by-id/x"]=often'; } > "$conf.r3"
n=$(calls); rsched $t0 "$conf.r3"
[[ $(calls) -eq $n ]] && grep -Fq 'must be a persistent' "$TMP/err" && grep -Fq 'Invalid SMART_READINGS interval' "$TMP/err" || fail 'bad SMART_READINGS keys accepted'
echo 'PASS: on-demand SMART self-tests (start preview and refusals, wake policy, lock, log; status/check states, standby, other-disk guard, notifications; scheduled runs; history export and prune; scheduled readings) with mocked smartctl'
