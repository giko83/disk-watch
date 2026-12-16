#!/usr/bin/env bash
# Offline tests for the disk quality report (#106) and the counters it reads:
# simulated histories (healthy, slow and rapid degradation, counter reset), mocked smartctl.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/state/health"
printf '#!/usr/bin/env bash\necho called >> "%s/forbidden"\nexit 99\n' "$TMP" > "$TMP/bin/smartctl"
chmod +x "$TMP/bin/smartctl"
export PATH="$TMP/bin:$PATH" DISK_WATCH_STATE_DIR="$TMP/state"
unset DISK_WATCH_CONFIG
conf="$TMP/conf"; printf 'TG_BOT_TOKEN=123456:SECRET-TOKEN-VALUE\n' > "$conf"
NOW=1796083200   # 2026-12-01T00:00:00Z
export DISK_WATCH_NOW_EPOCH=$NOW
C="$TMP/state/health/counters.tsv"
printf 'timestamp_utc\tid\tdevice\thealth\tpower_on_hours\tpower_cycles\treallocated\treported_uncorrect\tcommand_timeout\tpending\toffline_uncorrectable\tudma_crc_errors\tmedia_errors\tavailable_spare\tspare_threshold\tcritical_warning\twear_percent\twritten_gb\n' > "$C"
ts() { date -u -d "@$((NOW - $1 * 86400))" +%Y-%m-%dT%H:%M:%SZ; }
ata() { # days_ago id health realloc uncorrect pending offline crc [hours]
  printf '%s\t%s\t/dev/disk/by-id/ata-%s\t%s\t%s\t40\t%s\t%s\t0\t%s\t%s\t%s\tunavailable\tunavailable\tunavailable\tunavailable\tunavailable\t5000.00\n' \
    "$(ts "$1")" "$2" "$2" "$3" "${9:-$((30000 - $1 * 24))}" "$4" "$5" "$6" "$7" "$8" >> "$C"
}
nvme() { # days_ago id media spare threshold critical wear
  printf '%s\t%s\t/dev/disk/by-id/nvme-%s\tpassed\t%s\t10\tunavailable\tunavailable\tunavailable\tunavailable\tunavailable\tunavailable\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(ts "$1")" "$2" "$2" "$((9000 - $1 * 24))" "$3" "$4" "$5" "$6" "$7" "$((20000 - $1 * 50)).00" >> "$C"
}
for d in 120 90 60 30 7 0; do ata "$d" HEALTHY passed 0 0 0 0 0; done
for d in 120 90 60 30 7 0; do ata "$d" SLOW passed $(( (120 - d) / 30 )) 0 0 0 0; done
ata 120 RAPID passed 0 0 0 0 0; ata 10 RAPID passed 2 0 0 0 0; ata 3 RAPID passed 40 3 8 6 0; ata 0 RAPID passed 120 9 30 20 0
# Counter reset: the drive or a bridge reports a lower value later.
ata 60 RESET passed 50 0 0 0 0; ata 10 RESET passed 50 0 0 0 0; ata 0 RESET passed 3 0 0 0 0
# Cable trouble only: CRC errors grow, the media is fine.
ata 40 CABLE passed 0 0 0 0 10; ata 0 CABLE passed 0 0 0 0 25
ata 0 FAILED failed 0 0 0 0 0
nvme 60 NVOK 0 100 10 0 5; nvme 0 NVOK 0 100 10 0 6
nvme 0 NVBAD 2 9 10 4 96
# Only unavailable values: no score in either direction.
printf '%s\tBLANK\t/dev/disk/by-id/ata-BLANK\tunavailable%s\n' "$(ts 0)" "$(printf '\tunavailable%.0s' {1..14})" >> "$C"

q() { bash "$SCRIPT" --config "$conf" quality "$@"; }
score() { q --format tsv --device "$1" | awk -F '\t' 'NR==2 {print $7 " " $8}'; }
[[ $(score HEALTHY) == '0 minimal' ]] || fail "healthy disk scored $(score HEALTHY)"
s=$(score SLOW); [[ ${s% *} -ge 1 && ${s% *} -lt 20 ]] || fail "slow degradation scored $s"
[[ $(score RAPID) == '100 critical' ]] || fail "rapid degradation scored $(score RAPID)"
[[ $(score FAILED) == '100 critical' ]] || fail 'health FAILED not critical'
s=$(score CABLE); [[ ${s% *} -eq 10 ]] || fail "CRC growth not capped as cable item: $s"
[[ $(score NVOK) == '0 minimal' ]] || fail "healthy NVMe scored $(score NVOK)"
[[ $(score NVBAD) == '100 critical' ]] || fail 'NVMe critical warning/spare/wear not scored'
[[ $(score BLANK) == 'unavailable unavailable' ]] || fail 'unavailable values produced a score'

# Deltas: windows, partial history (~) and resets.
row=$(q --format tsv --device SLOW | awk -F '\t' 'NR==1 {for (i=1;i<=NF;i++) h[$i]=i} NR==2 {print $h["reallocated"], $h["reallocated_7d"], $h["reallocated_30d"], $h["reallocated_90d"]}')
[[ $row == '4 +1 +1 +3' ]] || fail "slow deltas: $row"
row=$(q --format tsv --device CABLE | awk -F '\t' 'NR==1 {for (i=1;i<=NF;i++) h[$i]=i} NR==2 {print $h["udma_crc_errors_30d"], $h["udma_crc_errors_90d"]}')
[[ $row == '+15 +15~' ]] || fail "partial window not marked: $row"
row=$(q --format tsv --device RESET | awk -F '\t' 'NR==1 {for (i=1;i<=NF;i++) h[$i]=i} NR==2 {print $h["reallocated_30d"], $7}')
[[ $row == 'reset 3' ]] || fail "counter reset not flagged or scored as growth: $row"

# Text output explains the items and the heuristic; jsonl is one object per disk.
out=$(q --device RAPID)
grep -Fq 'Risk score: 100/100 (critical)' <<<"$out" && grep -Fq 'pending sectors=30' <<<"$out" || fail 'text items'
grep -Fq 'can still fail without warning' <<<"$out" || fail 'missing heuristic disclaimer'
[[ $(q --format jsonl | wc -l) -eq 9 ]] || fail 'jsonl rows'
q --format jsonl --device BLANK | grep -Fq '"score":null' || fail 'jsonl unavailable score'
grep -Fq 'SECRET-TOKEN-VALUE' <<<"$out" && fail 'secret leaked'

# Weights are overridable and validated.
{ cat "$conf"; echo 'QUALITY_WEIGHT_UDMA_CRC_GROWTH=0'; } > "$conf.w"
[[ $(bash "$SCRIPT" --config "$conf.w" quality --format tsv --device CABLE | awk -F '\t' 'NR==2 {print $7}') == 0 ]] || fail 'weight override'
{ cat "$conf"; echo 'QUALITY_WEIGHT_PENDING=lots'; } > "$conf.w"
! bash "$SCRIPT" --config "$conf.w" quality >/dev/null 2>&1 || fail 'invalid weight accepted'
{ cat "$conf"; echo 'QUALITY_WEIGHT_TYPO=1'; } > "$conf.w"
! bash "$SCRIPT" --config "$conf.w" quality >/dev/null 2>&1 || fail 'unknown weight accepted'

# Older history from snapshots.tsv is used; stale data is flagged.
S="$TMP/state/health/snapshots.tsv"
printf 'timestamp_utc\tdevice\tid\tmodel\thealth\ttemperature_c\tpower_on_hours\treallocated\tpending\tmedia_errors\tgb_written\twear_percent\tlast_test\n' > "$S"
printf '%s\t/dev/sdz\tOLD\tOld Disk\tpassed\t35\t100\t1\t0\tunavailable\t10.00\tunavailable\tunavailable\n' "$(ts 40)" "$(ts 20)" >> "$S"
out=$(q --device OLD)
grep -Fq 'Disk: OLD (Old Disk)' <<<"$out" && grep -Fq 'STALE: last reading 20 days ago' <<<"$out" || fail 'snapshot history or staleness'
# Unknown counters format is refused, nothing guessed.
sed -i '1s/written_gb/written/' "$C"
! q >/dev/null 2>&1 || fail 'unknown counters header accepted'
[[ ! -e $TMP/forbidden ]] || fail 'quality called smartctl'

# Counters are parsed from smartctl output by health --refresh (NVMe fields here).
mkdir -p "$TMP/live"
cat > "$TMP/live/smartctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' 'Model Number: Sample NVMe' 'Serial Number: NVME-COUNT-1' 'NVMe Version: 1.4' \
  'SMART overall-health self-assessment test result: PASSED' 'Critical Warning: 0x04' 'Available Spare: 9%' \
  'Available Spare Threshold: 10%' 'Percentage Used: 96%' 'Power Cycles: 1,234' 'Power On Hours: 9,876' \
  'Media and Data Integrity Errors: 2'
MOCK
chmod +x "$TMP/live/smartctl"
PATH="$TMP/live:$PATH" bash "$SCRIPT" --state-dir "$TMP/live-state" health --device /dev/nvme0 --refresh --wake-ok >/dev/null 2>&1 || fail 'live refresh'
awk -F '\t' 'NR==2 && $2=="NVME-COUNT-1" && $5==9876 && $6==1234 && $13==2 && $14==9 && $15==10 && $16==4 && $17==96 {ok=1} END {exit !ok}' \
  "$TMP/live-state/health/counters.tsv" || { cat "$TMP/live-state/health/counters.tsv"; fail 'NVMe counters not parsed'; }
[[ $(stat -c %a "$TMP/live-state/health/counters.tsv") == 600 ]] || fail 'counters file not private'
PATH="$TMP/live:$PATH" bash "$SCRIPT" --state-dir "$TMP/live-state" health --device /dev/nvme0 --refresh --wake-ok >/dev/null 2>&1
PATH="$TMP/live:$PATH" bash "$SCRIPT" --state-dir "$TMP/live-state" health --device /dev/nvme0 --refresh --wake-ok --retain-per-disk 1 >/dev/null 2>&1
[[ $(wc -l < "$TMP/live-state/health/counters.tsv") -eq 2 ]] || fail 'retention not applied to counters'
echo 'PASS: quality score and trends (healthy, slow/rapid degradation, reset, cable, NVMe, unavailable, weights, snapshot fallback) from saved history only; counters parsed on refresh'
