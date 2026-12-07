#!/usr/bin/env bash
# Offline tests for device discovery and capability probing (#23): fake sysfs and
# /dev/disk/by-id trees, mocked smartctl. No real device is touched.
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
cat "$SMART_FIXTURE"; exit "${SMART_EXIT:-0}"
MOCK
chmod +x "$TMP/bin/smartctl"
export PATH="$TMP/bin:$PATH" SMART_CALL_LOG="$TMP/calls" DISK_WATCH_STATE_DIR="$TMP/state"
export DISK_WATCH_SYSFS_ROOT="$TMP/sys" DISK_WATCH_DEV_ROOT="$TMP/dev"
unset DISK_WATCH_CONFIG
: > "$TMP/calls"
conf="$TMP/conf"
printf 'TG_BOT_TOKEN=123456:SECRET-TOKEN-VALUE\n' > "$conf"

# Fake sysfs: a SATA HDD, a USB-SATA disk, an NVMe SSD and a loop device.
mk() { # kname devpath model serial rotational
  local d="$TMP/sys/devices/$2/block/$1"
  mkdir -p "$d/device" "$d/queue" "$TMP/sys/block"
  printf '%s\n' "$3" > "$d/device/model"; [[ -z $4 ]] || printf '%s\n' "$4" > "$d/device/serial"
  printf '%s\n' "$5" > "$d/queue/rotational"
  ln -s "../devices/$2/block/$1" "$TMP/sys/block/$1"
}
mk sda 'pci0000:00/0000:00:17.0/ata3/host2/target2:0:0/2:0:0:0' 'WDC WD40EFRX-68N' '' 1
mk sdb 'pci0000:00/0000:00:14.0/usb2/2-1/2-1:1.0/host6/target6:0:0/6:0:0:0' 'Expansion Desk' '' 1
mk nvme0n1 'pci0000:00/0000:00:1d.0/0000:3d:00.0/nvme/nvme0' 'Samsung SSD 980 1TB' 'S64ANS0T000001' 0
mk loop0 'virtual' 'x' '' 0
mkdir -p "$TMP/dev/disk/by-id"
for k in sda sdb nvme0n1; do : > "$TMP/dev/$k"; done
ln -s ../../sda "$TMP/dev/disk/by-id/ata-WDC_WD40EFRX-68N_WD-WCC7K0000001"
ln -s ../../sda "$TMP/dev/disk/by-id/wwn-0x50014ee2b0000001"
ln -s ../../sda "$TMP/dev/disk/by-id/ata-WDC_WD40EFRX-68N_WD-WCC7K0000001-part1"
ln -s ../../nvme0n1 "$TMP/dev/disk/by-id/nvme-eui.002538b000000001"
ln -s ../../nvme0n1 "$TMP/dev/disk/by-id/nvme-Samsung_SSD_980_1TB_S64ANS0T000001"
# sdb (USB) has no by-id link in this fixture.

out=$(bash "$SCRIPT" --config "$conf" devices)
[[ $(wc -l < "$TMP/calls") -eq 0 ]] || fail 'discovery called smartctl'
grep -Fq 'Use in config:  /dev/disk/by-id/ata-WDC_WD40EFRX-68N_WD-WCC7K0000001' <<<"$out" || fail 'sda by-id not preferred over wwn/part'
grep -Fq 'Use in config:  /dev/disk/by-id/nvme-Samsung_SSD_980_1TB_S64ANS0T000001' <<<"$out" || fail 'nvme by-id not preferred over eui'
grep -Fq 'no /dev/disk/by-id link; /dev/sdb can change after a reboot' <<<"$out" || fail 'missing volatile-name warning'
grep -q 'loop0' <<<"$out" && fail 'loop device listed'
grep -q '^   (, )' <<<"$out" && fail 'empty row printed'
grep -A6 '^/dev/sdb ' <<<"$out" | grep -Fq 'Standby check:  unknown' || fail 'USB standby treated as known'
grep -A6 '^/dev/sdb ' <<<"$out" | grep -Fq '(usb, hdd)' || fail 'USB bus not detected'
grep -A6 '^/dev/sda ' <<<"$out" | grep -Fq '(sata, hdd)' || fail 'SATA bus not detected'
grep -Fq 'SECRET-TOKEN-VALUE' <<<"$out" && fail 'secret leaked'
tsv=$(bash "$SCRIPT" --config "$conf" devices --format tsv)
[[ $(head -n 1 <<<"$tsv" | cut -f 2) == persistent_path && $(wc -l <<<"$tsv") -eq 4 ]] || fail 'tsv output'
{ cat "$conf"; echo 'WAKE_POLICY["/dev/disk/by-id/ata-WDC_WD40EFRX-68N_WD-WCC7K0000001"]=never-wake'; } > "$conf.nw"
grep -A4 '^/dev/sda ' <(bash "$SCRIPT" --config "$conf.nw" devices) | grep -Fq 'Wake policy:    never-wake' || fail 'policy not shown per disk'

# Probe: USB bridge that ignores -n standby (fixture from smartctl output).
cat > "$TMP/usb" <<'FIX'
CHECK POWER MODE not implemented, ignoring -n option
Device Model:     WDC WD40EFRX-68N32N0
Serial Number:    WD-WCC7K0000002
SMART support is: Available - device has SMART capability.
SMART support is: Enabled
Self-test supported.
FIX
export SMART_FIXTURE="$TMP/usb"
rc=0; bash "$SCRIPT" --config "$conf" devices --probe --device /dev/sdb >/dev/null 2>&1 || rc=$?
[[ $rc -eq 2 && $(wc -l < "$TMP/calls") -eq 0 ]] || fail 'probe without --wake-ok'
out=$(bash "$SCRIPT" --config "$conf" devices --probe --device /dev/sdb --wake-ok)
grep -Fq -- '-n standby -i -c -- /dev/sdb' "$TMP/calls" || fail 'probe did not use -n standby'
grep -Fq 'Power-state check: UNSUPPORTED' <<<"$out" && grep -Fq 'never-wake' <<<"$out" || fail 'ignored standby not flagged'
grep -Fq 'Self-tests:        supported' <<<"$out" || fail 'self-test capability'
# No power-mode line at all: unknown, treated as unsupported (never "safe").
grep -v 'CHECK POWER' "$TMP/usb" > "$TMP/silent"
SMART_FIXTURE="$TMP/silent" bash "$SCRIPT" --config "$conf" devices --probe --device /dev/sdb --wake-ok | grep -Fq 'unknown: no power mode reported, treat as unsupported' || fail 'unknown power state not fail-safe'
# Reported power mode: supported. Standby: not woken.
printf 'Power mode is:    ACTIVE or IDLE\n' | cat - "$TMP/silent" > "$TMP/ok"
SMART_FIXTURE="$TMP/ok" bash "$SCRIPT" --config "$conf" devices --probe --device /dev/sda --wake-ok | grep -Fq 'Power-state check: supported' || fail 'supported power check'
printf 'Device is in STANDBY mode, exit(2)\n' > "$TMP/sb"
SMART_FIXTURE="$TMP/sb" SMART_EXIT=2 bash "$SCRIPT" --config "$conf" devices --probe --device /dev/sda --wake-ok | grep -Fq 'in standby; not woken' || fail 'standby disk'
# Open failure (e.g. bridge without SAT): no SMART claimed.
printf 'Smartctl open device: /dev/sdb failed: Unknown USB bridge\n' > "$TMP/open"
rc=0; SMART_FIXTURE="$TMP/open" SMART_EXIT=2 bash "$SCRIPT" --config "$conf" devices --probe --device /dev/sdb --wake-ok > "$TMP/out" || rc=$?
[[ $rc -eq 1 ]] && grep -Fq 'SMART: unavailable' "$TMP/out" || fail 'unknown bridge'
# never-wake: refused before smartctl.
n=$(wc -l < "$TMP/calls")
rc=0; bash "$SCRIPT" --config "$conf.nw" devices --probe --device /dev/disk/by-id/ata-WDC_WD40EFRX-68N_WD-WCC7K0000001 --wake-ok 2>/dev/null || rc=$?
[[ $rc -eq 3 && $(wc -l < "$TMP/calls") -eq $n ]] || fail 'never-wake probe'

# Kernel names: warned in policy, refused as schedule keys.
{ cat "$conf"; echo 'WAKE_POLICY["/dev/sdb"]=never-wake'; } > "$conf.k"
bash "$SCRIPT" policy --config "$conf.k" | grep -Fq 'Warning: /dev/sdb is a kernel name' || fail 'volatile policy key not warned'
{ cat "$conf"; echo 'WAKE_POLICY_DEFAULT=allow-scheduled'; echo 'SELFTEST_SCHEDULE["/dev/sda"]="short:1"'; } > "$conf.s"
n=$(wc -l < "$TMP/calls")
DISK_WATCH_NOW_EPOCH=1796004000 TZ=UTC bash "$SCRIPT" --config "$conf.s" smart-test run-scheduled >/dev/null 2>"$TMP/err" || true
grep -Fq 'kernel name that can change' "$TMP/err" && [[ $(wc -l < "$TMP/calls") -eq $n ]] || fail 'volatile schedule key accepted'
echo 'PASS: device discovery (sysfs/by-id, bus, preferred persistent path), fail-safe capability probe incl. USB bridge ignoring -n standby, kernel-name guards'
