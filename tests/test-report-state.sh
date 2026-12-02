#!/usr/bin/env bash
# Offline: report commands (status/health/...) must read the same state
# directory as the monitor and alerts. No smartctl/journalctl is ever called.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/cfgstate/health" "$TMP/clistate/health"
for tool in smartctl journalctl; do
  printf '#!/usr/bin/env bash\necho called >> "%s/forbidden"\nexit 99\n' "$TMP" > "$TMP/bin/$tool"
done
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH"
unset DISK_WATCH_STATE_DIR DISK_WATCH_CONFIG
H=$'timestamp_utc\tdevice\tid\tmodel\thealth\ttemperature_c\tpower_on_hours\treallocated\tpending\tmedia_errors\tgb_written\twear_percent\tlast_test'
row() { printf '2026-11-01T00:00:00Z\t/dev/x\t%s\tModel\tpassed\t30\t1\t0\t0\t0\tunavailable\tunavailable\tunavailable\n' "$1"; }
{ echo "$H"; row CFG-DISK; } > "$TMP/cfgstate/health/snapshots.tsv"
{ echo "$H"; row CLI-DISK; } > "$TMP/clistate/health/snapshots.tsv"
cat > "$TMP/conf" <<CONF
TRANSPORT=mail
STATE_DIR='$TMP/cfgstate'
ALERT_DEVICE_THRESHOLDS["CFG-DISK:TEMP_WARN"]=50
CONF

# --config before a report command is accepted and its STATE_DIR is honored.
bash "$SCRIPT" --config "$TMP/conf" disks > "$TMP/out" || fail '--config before disks rejected'
grep -q 'CFG-DISK' "$TMP/out" || fail 'config STATE_DIR ignored by disks'
# DISK_WATCH_CONFIG is honored the same way.
DISK_WATCH_CONFIG="$TMP/conf" bash "$SCRIPT" health > "$TMP/out"
grep -q 'CFG-DISK' "$TMP/out" || fail 'DISK_WATCH_CONFIG STATE_DIR ignored by health'
# Leading --state-dir wins over the config.
bash "$SCRIPT" --config "$TMP/conf" --state-dir "$TMP/clistate" disks > "$TMP/out"
grep -q 'CLI-DISK' "$TMP/out" || fail 'leading --state-dir not preferred'
# A trailing --state-dir (existing syntax) still wins.
bash "$SCRIPT" --config "$TMP/conf" disks --state-dir "$TMP/clistate" > "$TMP/out"
grep -q 'CLI-DISK' "$TMP/out" || fail 'trailing --state-dir not preferred'
# Environment state dir wins over the config file.
DISK_WATCH_STATE_DIR="$TMP/clistate" bash "$SCRIPT" --config "$TMP/conf" disks > "$TMP/out"
grep -q 'CLI-DISK' "$TMP/out" || fail 'DISK_WATCH_STATE_DIR not preferred over config'
# A missing/unreadable config never breaks read-only reports.
bash "$SCRIPT" --config "$TMP/missing" --state-dir "$TMP/clistate" status > "$TMP/out" || fail 'status needs config'

# status reflects active SMART alert conditions from alerts.state.
grep -Fq 'Last alert: unavailable (no active SMART alert conditions)' "$TMP/out" || fail 'no-alert status text'
printf 'CLI-DISK:TEMP\twarn\t1764547200\nCLI-DISK:PENDING\tcrit\t1764550800\n' > "$TMP/clistate/alerts.state"
bash "$SCRIPT" --state-dir "$TMP/clistate" status > "$TMP/out"
grep -Fq 'Active SMART alert conditions: 2 (last notified 2025-12-01T01:00:00Z)' "$TMP/out" || { cat "$TMP/out"; fail 'active alert status'; }
bash "$SCRIPT" --state-dir "$TMP/clistate" status --format tsv > "$TMP/out"
grep -Fxq $'last_alert\t2025-12-01T01:00:00Z' "$TMP/out" && grep -Fxq $'active_alerts\t2' "$TMP/out" || { cat "$TMP/out"; fail 'tsv alert status'; }

[[ ! -e $TMP/forbidden ]] || fail 'smartctl or journalctl was called'
echo 'report state tests passed'
