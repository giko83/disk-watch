#!/usr/bin/env bash
# Offline fixture coverage: neither real disks nor journald nor Telegram touched.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin"
cat > "$TMP/bin/smartctl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$SMART_CALL_LOG"
case "$SMART_SCENARIO" in
nvme)
 cat <<'TEXT'
Model Number:                       Sample NVMe
Serial Number:                      NVME-TEST-0001
SMART overall-health self-assessment test result: PASSED
Temperature:                        40 Celsius
Percentage Used:                    12%
Data Units Written:                 2,000 [1.02 GB]
Power On Hours:                     100
Media and Data Integrity Errors:    0
Self-test status: Extended self-test in progress (13% completed)
TEXT
 exit 8 ;;
metrics_nvme)
 printf '%s\n' 'Model Number:     Sample NVMe' 'Serial Number:    METRICS-NVME' \
   'NVMe Version: 1.4' 'Temperature: 40 Celsius' 'Percentage Used: 112%' \
   "Data Units Written: ${METRIC_COUNTER:?}"
 ;;
metrics_sata)
 cat <<'TEXT'
Device Model:     SATA test SSD
Serial Number:    METRICS-SATA
SATA Version is:  SATA 3.3
ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE
202 Percent_Lifetime_Remain 0x0032    084   084   000    Old_age   Always       -       0
173 Avg_Block-Erase_Count   0x0032    098   098   000    Old_age   Always       -       123
241 Total_LBAs_Written      0x0032    100   100   000    Old_age   Always       -       262144
TEXT
 if [[ ${METRIC_UNIT:-} == mib ]]; then
   printf '%s\n' '242 Host_Writes_32MiB 0x0032 100 100 000 Old_age Always - 3'
 elif [[ ${METRIC_UNIT:-} == lba ]]; then
   printf '%s\n' 'Sector Sizes: 4096 bytes logical, 4096 bytes physical'
 fi
 ;;
ata)
 cat <<'TEXT'
Device Model:     ATA test disk
Serial Number:    ATA-TEST-0002
SMART overall-health self-assessment test result: PASSED
ID# ATTRIBUTE_NAME          FLAG     VALUE WORST THRESH TYPE      UPDATED  WHEN_FAILED RAW_VALUE
  9 Power_On_Hours          0x0032   098   098   000    Old_age   Always       -       4512
194 Temperature_Celsius     0x0022   101   100   000    Old_age   Always       -       37
197 Current_Pending_Sector  0x0012   100   100   000    Old_age   Always       -       3
TEXT
 ;;
scsi_usb)
 cat <<'TEXT'
Vendor:                         Example
Product:                        USB/SCSI bridge
Serial number:                  USB-SCSI-0003   
LU WWN Device Id:               5 000cca 999999999
SMART Health Status:            OK
TEXT
 ;;
scsi_no_serial)
 cat <<'TEXT'
Product:                        USB bridge without exposed serial
SMART Health Status:            OK
TEXT
 ;;
ata_wwn)
 cat <<'TEXT'
Device Model:                   ATA drive without serial
LU WWN Device Id:               5 000cca 123456789
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
wwn_compact)
 cat <<'TEXT'
Device Model:                   Same drive, changed /dev path
WWN Device Id:                  5000CCA123456789
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
wwn_invalid)
 cat <<'TEXT'
Device Model:                   Drive with malformed WWN
LU WWN Device Id:               5 000cca 12345678g
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
placeholder_serial_wwn)
 cat <<'TEXT'
Device Model:                   USB bridge with placeholder serial
Serial number:                  UNKNOWN
LU WWN Device Id:               5 000cca 555555555
SMART Health Status:            OK
TEXT
 ;;
placeholder_serial_no_wwn)
 cat <<'TEXT'
Product:                        USB bridge without stable ID
Serial Number:                  N/A
SMART Health Status:            OK
TEXT
 ;;
zero_serial_wwn)
 cat <<'TEXT'
Device Model:                   Drive with zero-only serial and valid WWN
Serial Number:                  0000000000000000
LU WWN Device Id:               5 000cca 777777777
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
oem_serial_no_wwn)
 cat <<'TEXT'
Product:                        USB bridge with OEM filler serial
Serial number:                  To Be Filled By O.E.M.
SMART Health Status:            OK
TEXT
 ;;
separator_placeholder)
 cat <<'TEXT'
Device Model:                   USB bridge with separator-only placeholder
Serial Number:                  00:00-00_00.00
LU WWN Device Id:               5 000cca 666666666
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
slash_placeholder)
 cat <<'TEXT'
Device Model:                   USB bridge with slash-delimited zero serial
Serial Number:                  00/00/00/00
LU WWN Device Id:               5 000cca 444444444
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
numeric_serial)
 cat <<'TEXT'
Device Model:                   Drive with real numeric serial
Serial Number:                  000000001234
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
zero_wwn)
 cat <<'TEXT'
Device Model:                   Drive with all-zero WWN
WWN Device Id:                  0000000000000000
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
all_f_serial_wwn)
 cat <<'TEXT'
Device Model:                   Drive with all-F serial and valid WWN
Serial Number:                  FFFFFFFFFFFFFFFF
LU WWN Device Id:               5 000cca 888888888
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
all_f_wwn)
 cat <<'TEXT'
Device Model:                   Drive with all-F WWN
WWN Device Id:                  FFFFFFFFFFFFFFFF
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
all_f_wwn_spaced)
 cat <<'TEXT'
Device Model:                   Drive with spaced all-F WWN
LU WWN Device Id:               f Ffffff FfFfFfFfF
SMART overall-health self-assessment test result: PASSED
TEXT
 ;;
fail)
 echo 'smartctl: device not found' >&2
 exit 2 ;;
status_1|status_2|status_4|status_128)
 cat <<'TEXT'
Model Number:                       SMART status bitmask fixture
Serial Number:                      STATUS-TEST-0004
SMART overall-health self-assessment test result: PASSED
Temperature:                        32 Celsius
TEXT
 exit "${SMART_SCENARIO#status_}" ;;
*)
 echo 'unexpected scenario' >&2; exit 3;;
esac
MOCK
chmod +x "$TMP/bin/smartctl"
export PATH="$TMP/bin:$PATH" SMART_CALL_LOG="$TMP/calls" SMART_SCENARIO=nvme
script="$ROOT/disk-watch.sh"
st="$TMP/state folder"
# All default commands must work without config or SMART calls and without
# creating state when none exists.
bash "$script" status --state-dir "$st" > "$TMP/output"
grep -Fq 'SMART history: unavailable' "$TMP/output" || fail 'empty history diagnostic missing'
bash "$script" health --state-dir "$st" > "$TMP/output"
[[ ! -e "$TMP/calls" && ! -d "$st" ]] || fail 'cached report unexpectedly probed disk or wrote state'
# A read request that specifies a device must not trigger a probe.
bash "$script" history --device NVME-TEST-0001 --state-dir "$st" >/dev/null
[[ ! -e "$TMP/calls" ]] || fail 'history unexpectedly ran smartctl'
# Explicit opt-in is mandatory before any device access.
if bash "$script" health --device /dev/null --refresh --state-dir "$st" >"$TMP/output" 2>&1; then fail 'SMART refresh accepted without wake-ok'; fi
if bash "$script" health --device /dev/null --wake-ok --state-dir "$st" >"$TMP/output" 2>&1; then fail 'SMART wake-ok accepted without refresh'; fi
[[ ! -e "$TMP/calls" ]] || fail 'unsafe option path invoked smartctl'
# Volatile identity fallback must be explicit, without extra device probes.
export SMART_SCENARIO=scsi_no_serial
bash "$script" health --device /dev/identity-fallback --refresh --wake-ok --state-dir "$st" > "$TMP/out" 2>"$TMP/identity-warning"
grep -Fq 'SMART identity warning: no reliable serial/WWN' "$TMP/identity-warning" || fail 'missing volatile identity warning'
grep -Fq '/dev/identity-fallback' "$TMP/identity-warning" || fail 'missing fallback path in warning'
rm -rf -- "$st"
: > "$TMP/calls"
export SMART_SCENARIO=nvme
# Mock NVMe test with SMART failing exit bits despite useful data.
bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/calls") -eq 1 ]] || fail 'expected one explicit SMART invocation'
grep -Fq 'NVME-TEST-0001' "$TMP/out" || fail 'missing NVMe serial'
grep -Fq $'\tpassed\t40\t100\tunavailable\tunavailable\t0\t1.02\t12\tin_progress' "$TMP/out" || fail 'missing or incorrect NVMe metrics'
[[ -s "$st/health/snapshots.tsv" ]] || fail 'snapshot not saved'
# Cached CLI never runs smartctl, including health with --device but no refresh.
bash "$script" disks --state-dir "$st" > "$TMP/out"
bash "$script" health --device /dev/null --state-dir "$st" > "$TMP/out"
bash "$script" status --state-dir "$st" > "$TMP/out"
grep -Fq 'Last alert: unavailable' "$TMP/out" || fail 'missing explicit unavailable alert status'
grep -Fq 'Snapshots: 1' "$TMP/out" || fail 'snapshot count wrong'
[[ $(wc -l < "$TMP/calls") -eq 1 ]] || fail 'cached command ran smartctl'
# Add a second drive, verify history filtering, unavailable fields and date range.
export SMART_SCENARIO=ata
bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
grep -Fq $'ATA-TEST-0002\tATA test disk\tpassed\t37\t4512\tunavailable\t3' "$TMP/out" || fail 'ATA parsing wrong'
bash "$script" disks --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 3 ]] || fail 'inventory should contain header plus two disks'
bash "$script" health --device NVME-TEST-0001 --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 2 ]] || fail 'cached health filter did not select one disk'
bash "$script" history --device NVME-TEST-0001 --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 2 ]] || fail 'serial filter failed'
bash "$script" history --device /dev/zero --state-dir "$st" --format tsv > "$TMP/out"
grep -Fq 'ATA-TEST-0002' "$TMP/out" || fail 'device-path filter failed'
bash "$script" report --since 2999-01-01 --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 1 ]] || fail 'future since filter failed'
bash "$script" report --since 2000-01-01 --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 3 ]] || fail 'past since filter failed'
export SMART_SCENARIO=fail
if bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$st" > "$TMP/out" 2>&1; then fail 'unreadable SMART report was accepted'; fi
[[ $(wc -l < "$st/health/snapshots.tsv") -eq 3 ]] || fail 'failed SMART probe wrote snapshot'
[[ $(wc -l < "$TMP/calls") -eq 3 ]] || fail 'unexpected probe count'
# Synthetic SCSI/USB text uses a lowercase "number" label. Its firmware serial
# must be the cache ID, not the transient /dev path; missing metrics stay absent.
export SMART_SCENARIO=scsi_usb
bash "$script" health --device /dev/full --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$3=="USB-SCSI-0003" {if ($2!="/dev/full" || $4!="unavailable" || $5!="passed" || $6!="unavailable" || $11!="unavailable") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'SCSI/USB serial or unavailable metric parsing wrong'
bash "$script" history --device USB-SCSI-0003 --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 2 ]] || fail 'SCSI/USB serial history filter failed'
# A bridge without a serial must still use the explicit path, never invent an ID.
export SMART_SCENARIO=scsi_no_serial
bash "$script" health --device /dev/random --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$2=="/dev/random" {if ($3!="/dev/random" || $4!="unavailable" || $5!="passed" || $6!="unavailable") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'missing serial should fall back to device path'
[[ $(wc -l < "$TMP/calls") -eq 5 ]] || fail 'unexpected USB mock probe count'
# A validated WWN supplies a stable cache ID when the firmware serial is absent.
# Two /dev paths and WWN label formats must map to the same history identity.
export SMART_SCENARIO=ata_wwn
bash "$script" health --device /dev/urandom --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$2=="/dev/urandom" {if ($3!="wwn:5000cca123456789" || $5!="passed") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'spaced LU WWN identity parsing failed'
export SMART_SCENARIO=wwn_compact
bash "$script" health --device /dev/tty --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
bash "$script" history --device wwn:5000cca123456789 --state-dir "$st" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/out") -eq 3 ]] || fail 'same WWN on different paths should share history'
# Malformed WWNs must not become a guessed persistent identifier.
export SMART_SCENARIO=wwn_invalid
bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with malformed WWN" {if ($2!="/dev/null" || $3!="/dev/null") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'malformed WWN should fall back to device path'
[[ $(wc -l < "$TMP/calls") -eq 8 ]] || fail 'unexpected WWN mock probe count'
# Placeholder serials are not unique identities: use a valid WWN if present,
# otherwise keep the explicit path. An all-zero WWN must not merge histories.
export SMART_SCENARIO=placeholder_serial_wwn
bash "$script" health --device /dev/stdin --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="USB bridge with placeholder serial" {if ($3!="wwn:5000cca555555555") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'placeholder serial should defer to valid WWN'
export SMART_SCENARIO=placeholder_serial_no_wwn
bash "$script" health --device /dev/stdout --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$2=="/dev/stdout" {if ($3!="/dev/stdout") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'placeholder serial without WWN should use path'
export SMART_SCENARIO=zero_wwn
bash "$script" health --device /dev/stderr --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with all-zero WWN" {if ($3!="/dev/stderr") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'all-zero WWN should not become shared identity'
# Zero-only and OEM factory filler serials must not collide across drives.
# A genuine numeric serial with nonzero digits remains a valid identifier.
export SMART_SCENARIO=zero_serial_wwn
bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with zero-only serial and valid WWN" {if ($3!="wwn:5000cca777777777") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'zero-only serial should defer to WWN'
export SMART_SCENARIO=oem_serial_no_wwn
bash "$script" health --device /dev/disk/by-id/mock-oem --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$2=="/dev/disk/by-id/mock-oem" {if ($3!="/dev/disk/by-id/mock-oem") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'OEM filler serial should fall back to device path'
export SMART_SCENARIO=numeric_serial
bash "$script" health --device /dev/random --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with real numeric serial" {if ($3!="000000001234") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'real numeric serial must retain precedence'
[[ $(wc -l < "$TMP/calls") -eq 14 ]] || fail 'unexpected placeholder identity probe count'
# All-F serials/WWNs are unprogrammed sentinels, not unique disk IDs.
# A usable WWN must still win over an all-F serial; all-F WWNs must fall
# back to the explicitly supplied path, including when spaced by smartctl.
export SMART_SCENARIO=all_f_serial_wwn
bash "$script" health --device /dev/loop97 --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with all-F serial and valid WWN" {if ($3!="wwn:5000cca888888888") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'all-F serial should defer to valid WWN'
export SMART_SCENARIO=all_f_wwn
bash "$script" health --device /dev/loop98 --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with all-F WWN" {if ($3!="/dev/loop98") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'all-F WWN should use explicit device path'
export SMART_SCENARIO=all_f_wwn_spaced
bash "$script" health --device /dev/loop99 --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="Drive with spaced all-F WWN" {if ($3!="/dev/loop99") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'spaced all-F WWN should use explicit device path'
[[ $(wc -l < "$TMP/calls") -eq 17 ]] || fail 'unexpected all-F placeholder mock probe count'
# Reject unsafe snapshot paths before the SMART probe, not just before write.
# A symlinked lock must not truncate its target; a FIFO must not hang refresh.
mkdir -p "$TMP/redirected" "$TMP/health-linked-dir" "$TMP/health-linked-lock/health" \
  "$TMP/health-fifo-lock/health" "$TMP/health-linked-db/health" \
  "$TMP/health-hardlink-lock/health" "$TMP/health-hardlink-db/health" \
  "$TMP/health-dangling-lock/health" "$TMP/health-dangling-db/health"
ln -s "$TMP/redirected" "$TMP/health-linked-state"
ln -s "$TMP/redirected" "$TMP/health-linked-dir/health"
printf 'DO NOT TOUCH\n' > "$TMP/sentinel"
ln -s "$TMP/sentinel" "$TMP/health-linked-lock/health/.snapshots.lock"
ln -s "$TMP/sentinel" "$TMP/health-linked-db/health/snapshots.tsv"
# Hard links bypass symlink checks but can overwrite an unrelated file.
ln "$TMP/sentinel" "$TMP/health-hardlink-lock/health/.snapshots.lock"
ln "$TMP/sentinel" "$TMP/health-hardlink-db/health/snapshots.tsv"
ln -s "$TMP/missing-lock" "$TMP/health-dangling-lock/health/.snapshots.lock"
ln -s "$TMP/missing-db" "$TMP/health-dangling-db/health/snapshots.tsv"
mkfifo "$TMP/health-fifo-lock/health/.snapshots.lock"
probes_before=$(wc -l < "$TMP/calls")
export SMART_SCENARIO=ata
for bad in health-linked-state health-linked-dir health-linked-lock health-linked-db health-fifo-lock health-hardlink-lock health-hardlink-db health-dangling-lock health-dangling-db; do
  if bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$TMP/$bad" > "$TMP/out" 2>&1; then
    fail "unsafe snapshot storage $bad was accepted"
  fi
  grep -Fq 'Unsafe SMART snapshot storage path' "$TMP/out" ||
    fail "missing unsafe snapshot storage diagnostic for $bad"
done
[[ $(wc -l < "$TMP/calls") -eq "$probes_before" ]] || fail 'unsafe storage probed SMART hardware'
[[ $(cat "$TMP/sentinel") == 'DO NOT TOUCH' ]] || fail 'linked target was changed'
[[ $(stat -c %h -- "$TMP/sentinel") == 3 ]] || fail 'hardlink test setup unexpectedly changed'
[[ ! -e "$TMP/redirected/snapshots.tsv" ]] || fail 'symlinked directory received snapshot'
# Ancestors of the state directory must also be checked before SMART access.
# A symlinked parent is unsafe even when the state/health leaf is not linked.
mkdir -p "$TMP/ancestor-target"
ln -s "$TMP/ancestor-target" "$TMP/ancestor-link"
printf 'NOT A DIRECTORY\n' > "$TMP/ancestor-file"
for bad_state in "$TMP/ancestor-link/nested" "$TMP/ancestor-file/nested"; do
  if bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$bad_state" > "$TMP/out" 2>&1; then
    fail "unsafe ancestor $bad_state was accepted"
  fi
  grep -Fq 'Unsafe SMART snapshot storage path' "$TMP/out" ||
    fail "missing unsafe ancestor diagnostic for $bad_state"
done
[[ $(wc -l < "$TMP/calls") -eq "$probes_before" ]] || fail 'unsafe ancestor triggered SMART probe'
[[ ! -e "$TMP/ancestor-target/nested/health/snapshots.tsv" ]] || fail 'symlink ancestor received snapshot'
# Reject incompatible or unterminated snapshot headers before probing SMART.
# Existing bytes must remain intact: never silently mix history schemas.
bad_header_state="$TMP/health-invalid-header"
mkdir -p "$bad_header_state/health"
printf 'timestamp_utc\tdevice\tlegacy_id\n' > "$bad_header_state/health/snapshots.tsv"
cp "$bad_header_state/health/snapshots.tsv" "$TMP/bad-header-original"
probes_before=$(wc -l < "$TMP/calls")
if bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$bad_header_state" > "$TMP/out" 2>&1; then
  fail 'incompatible snapshot header was accepted'
fi
grep -Fq 'Incompatible SMART snapshot header' "$TMP/out" || fail 'missing incompatible header diagnostic'
cmp -s "$TMP/bad-header-original" "$bad_header_state/health/snapshots.tsv" || fail 'incompatible history was modified'
# A correct-looking header without its final newline is also unsafe to append.
printf '%s' "$(head -n 1 "$st/health/snapshots.tsv")" > "$bad_header_state/health/snapshots.tsv"
cp "$bad_header_state/health/snapshots.tsv" "$TMP/bad-header-original"
if bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$bad_header_state" > "$TMP/out" 2>&1; then
  fail 'unterminated snapshot header was accepted'
fi
grep -Fq 'Incompatible SMART snapshot header' "$TMP/out" || fail 'missing unterminated header diagnostic'
cmp -s "$TMP/bad-header-original" "$bad_header_state/health/snapshots.tsv" || fail 'unterminated history was modified'
[[ $(wc -l < "$TMP/calls") -eq "$probes_before" ]] || fail 'invalid snapshot header triggered SMART probe'
# Refuse damaged historical data rows as well as damaged headers. A truncated
# final line could otherwise be joined to a new snapshot during append.
bad_row_state="$TMP/health-invalid-rows"
mkdir -p "$bad_row_state/health"
valid_header=$(head -n 1 "$st/health/snapshots.tsv")
valid_row=$(sed -n '2p' "$st/health/snapshots.tsv")
probes_before=$(wc -l < "$TMP/calls")
for scenario in short extra blank-id unterminated bad-utc-offset bad-calendar bad-clock bad-health bad-test bad-temp bad-hours bad-sectors bad-written bad-wear empty-metric; do
  printf '%s\n' "$valid_header" > "$bad_row_state/health/snapshots.tsv"
  case $scenario in
    short) printf '2026-10-29T12:00:00Z\t/dev/fake\n' >> "$bad_row_state/health/snapshots.tsv" ;;
    extra) printf '%s\textra\n' "$valid_row" >> "$bad_row_state/health/snapshots.tsv" ;;
    blank-id) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$3=""; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-utc-offset) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$1="2026-10-29T12:00:00+01:00"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-calendar) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$1="2026-02-29T12:00:00Z"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-clock) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$1="2026-10-29T24:00:00Z"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-health) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$5="healthy"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-test) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$13="success"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-temp) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$6="-10"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-hours) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$7="NaN"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-sectors) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$9="2e3"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-written) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$11="1e6"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    bad-wear) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$12="-1"; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    empty-metric) printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$8=""; print}' >> "$bad_row_state/health/snapshots.tsv" ;;
    unterminated) printf '%s' "$valid_row" >> "$bad_row_state/health/snapshots.tsv" ;;
  esac
  cp "$bad_row_state/health/snapshots.tsv" "$TMP/bad-row-original"
  if bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$bad_row_state" > "$TMP/out" 2>&1; then
    fail "malformed snapshot $scenario row was accepted"
  fi
  grep -Fq 'Malformed SMART snapshot rows' "$TMP/out" || fail "missing malformed $scenario row diagnostic"
  cmp -s "$TMP/bad-row-original" "$bad_row_state/health/snapshots.tsv" || fail "malformed $scenario history was modified"
done
[[ $(wc -l < "$TMP/calls") -eq "$probes_before" ]] || fail 'malformed snapshot rows triggered SMART probe'
# A valid leap-day UTC timestamp in existing history must remain appendable.
leap_state="$TMP/health-valid-leap"
mkdir -p "$leap_state/health"
printf '%s\n' "$valid_header" > "$leap_state/health/snapshots.tsv"
printf '%s\n' "$valid_row" | awk -F '\t' 'BEGIN {OFS="\t"} {$1="2024-02-29T23:59:59Z"; print}' >> "$leap_state/health/snapshots.tsv"
export SMART_SCENARIO=ata
bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$leap_state" --format tsv > "$TMP/out"
[[ $(wc -l < "$TMP/calls") -eq $((probes_before + 1)) ]] || fail 'valid leap day was rejected or probed more than once'
[[ $(wc -l < "$leap_state/health/snapshots.tsv") -eq 3 ]] || fail 'valid leap-day history did not append'
grep -Fq '2024-02-29T23:59:59Z' "$leap_state/health/snapshots.tsv" || fail 'valid leap-day history changed'
# Opt-in per-ID retention keeps the newest rows without changing the
# append-only default. All SMART calls here use the local mock.
retention_state="$TMP/retention state"
export SMART_SCENARIO=ata
for i in 1 2 3; do
  bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$retention_state" >/dev/null
done
export SMART_SCENARIO=nvme
for i in 1 2; do
  bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$retention_state" >/dev/null
done
bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$retention_state" --retain-per-disk 2 >/dev/null
awk -F '\t' 'NR>1 {n[$3]++} END {if(n["ATA-TEST-0002"]!=2 || n["NVME-TEST-0001"]!=2) exit 1}' "$retention_state/health/snapshots.tsv" || fail 'retention did not keep two newest rows per disk'
[[ $(wc -l < "$retention_state/health/snapshots.tsv") -eq 5 ]] || fail 'retention damaged header or row count'
[[ $(stat -c %a "$retention_state/health/snapshots.tsv") == 600 ]] || fail 'retained history is not private'
probes_before=$(wc -l < "$TMP/calls")
cp "$retention_state/health/snapshots.tsv" "$TMP/retention-before-invalid"
for invalid in 0 -1 abc 0001; do
  if bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$retention_state" --retain-per-disk "$invalid" > "$TMP/out" 2>&1; then
    fail "invalid retention limit $invalid accepted"
  fi
done
if bash "$script" health --device /dev/null --state-dir "$retention_state" --retain-per-disk 2 > "$TMP/out" 2>&1; then
  fail 'retention accepted without explicit refresh/wake consent'
fi
[[ $(wc -l < "$TMP/calls") -eq "$probes_before" ]] || fail 'invalid retention options probed disk'
cmp -s "$TMP/retention-before-invalid" "$retention_state/health/snapshots.tsv" || fail 'invalid retention modified history'
# Failure injection in the pruning awk must preserve the existing file and
# remove private staging files, even though the explicitly authorized probe ran.
real_awk=$(command -v awk)
cat > "$TMP/bin/awk" <<MOCK_AWK
#!/usr/bin/env bash
if [[ \${FAIL_METRIC_MIGRATION:-0} == 1 && "\$*" == *"bytes_per_unit"* ]]; then exit 88; fi
if [[ \${FAIL_RETENTION_AWK:-0} == 1 && "\$*" == *".snapshots-retain-input."* ]]; then exit 87; fi
exec "$real_awk" "\$@"
MOCK_AWK
chmod +x "$TMP/bin/awk"
if FAIL_RETENTION_AWK=1 bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$retention_state" --retain-per-disk 2 > "$TMP/out" 2>&1; then
  fail 'retention accepted failed awk generation'
fi
grep -Fq 'Cannot build retained SMART history' "$TMP/out" || fail 'retention failure diagnostic missing'
cmp -s "$TMP/retention-before-invalid" "$retention_state/health/snapshots.tsv" || fail 'failed retention modified history'
if find "$retention_state/health" -maxdepth 1 -name '.snapshots-retain-*' | grep -q .; then fail 'retention left staging files'; fi
unset FAIL_RETENTION_AWK
export SMART_SCENARIO=ata
bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$retention_state" --retain-per-disk 1 >/dev/null
awk -F '\t' 'NR>1 {n[$3]++} END {if(n["ATA-TEST-0002"]!=1 || n["NVME-TEST-0001"]!=1) exit 1}' "$retention_state/health/snapshots.tsv" || fail 'one-per-disk retention failed'
bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$retention_state" >/dev/null
awk -F '\t' 'NR>1 {n[$3]++} END {if(n["ATA-TEST-0002"]!=2 || n["NVME-TEST-0001"]!=1) exit 1}' "$retention_state/health/snapshots.tsv" || fail 'default append-only behavior changed'
# smartctl exit status is a bitmask. Even a plausible SMART header must not
# be persisted if command, device-open or SMART-command bits (0-2) are set.
# In particular, opt-in retention must not prune history on such a failure.
cp "$retention_state/health/snapshots.tsv" "$TMP/status-mask-original"
probes_before=$(wc -l < "$TMP/calls")
for code in 1 2 4; do
  export SMART_SCENARIO="status_$code"
  if bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$retention_state" --retain-per-disk 1 > "$TMP/out" 2>&1; then
    fail "smartctl acquisition error bit $code accepted despite valid-looking header"
  fi
  grep -Fq "SMART acquisition failed (smartctl exit mask $code" "$TMP/out" ||
    fail "missing smartctl exit-mask diagnostic for $code"
  cmp -s "$TMP/status-mask-original" "$retention_state/health/snapshots.tsv" ||
    fail "failed smartctl status $code changed or pruned existing history"
done
[[ $(wc -l < "$TMP/calls") -eq $((probes_before + 3)) ]] ||
  fail 'smartctl exit-mask rejection made unexpected number of probes'
if find "$retention_state/health" -maxdepth 1 -name '.snapshots-retain-*' | grep -q .; then
  fail 'smartctl acquisition error left retention staging files'
fi
# Higher status bits are health/error-log findings, not acquisition failure.
# Preserve a usable report even with bit 7 set (existing NVMe mock covers bit 3).
export SMART_SCENARIO=status_128
status_state="$TMP/status-mask-accepted"
bash "$script" health --device /dev/null --refresh --wake-ok --state-dir "$status_state" --format tsv > "$TMP/out"
[[ $(wc -l < "$status_state/health/snapshots.tsv") -eq 2 ]] ||
  fail 'smartctl health-status bit 7 incorrectly rejected usable snapshot'
grep -Fq 'STATUS-TEST-0004' "$TMP/out" ||
  fail 'smartctl high-bit snapshot content missing'
# Refuse /dev path traversal and ambiguous components before any SMART access.
# Valid nested /dev/disk/by-id paths remain allowed by the lexical guard.
probes_before=$(wc -l < "$TMP/calls")
for invalid_device in /dev/../tmp/fake /dev/./sda /dev//sda /dev/disk/../../etc/passwd /dev/sda/..; do
  if bash "$script" health --device "$invalid_device" --refresh --wake-ok --state-dir "$TMP/rejected-paths" > "$TMP/out" 2>&1; then
    fail "unsafe device path accepted: $invalid_device"
  fi
  grep -Fq 'Explicit /dev/... path required' "$TMP/out" || fail "missing unsafe device path diagnostic"
done
[[ $(wc -l < "$TMP/calls") -eq "$probes_before" ]] || fail 'unsafe device path triggered SMART access'
[[ ! -e "$TMP/rejected-paths/health/snapshots.tsv" ]] || fail 'unsafe device path created snapshot'
# Separator-formatted all-zero serials are placeholders, not stable IDs.
export SMART_SCENARIO=separator_placeholder
bash "$script" health --device /dev/zero --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$4=="USB bridge with separator-only placeholder" {if ($3!="wwn:5000cca666666666") exit 1; found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'separator-only zero serial should defer to WWN'
# Slash-separated zero serials are placeholders, not persistent disk IDs.
export SMART_SCENARIO=slash_placeholder
bash "$script" health --device /dev/full --refresh --wake-ok --state-dir "$st" --format tsv > "$TMP/out"
awk -F '\t' '$3=="wwn:5000cca444444444" {found=1} END {if (!found) exit 1}' "$TMP/out" || fail 'slash-delimited zero serial was accepted as stable ID'
# Restore the scenario for subsequent fixtures.
# Use a deterministic clock and counters beyond the exact range of awk numbers.
cat > "$TMP/bin/date" <<'MOCK_DATE'
#!/usr/bin/env bash
printf '%s\n' "${METRIC_DATE:?}"
MOCK_DATE
chmod +x "$TMP/bin/date"
metrics_state="$TMP/metrics state"
metrics_refresh() {
  METRIC_DATE="2026-11-30T09:00:$1Z" SMART_SCENARIO="$2" bash "$script" health \
    --device "$3" --state-dir "$metrics_state" --refresh --wake-ok --format metrics-tsv > "$TMP/metrics"
}
# Simulate an existing 13-column history created by v0.1.0.
mkdir -p "$metrics_state/health"
metrics_db="$metrics_state/health/snapshots.tsv"
cut -f 1-13 "$st/health/snapshots.tsv" | head -n 2 > "$metrics_db"
cp "$metrics_db" "$TMP/legacy"
bash "$script" report --state-dir "$metrics_state" --format metrics-tsv > "$TMP/metrics"
awk -F '\t' 'NR==2 {exit !(NF==26 && $22=="unavailable" && $23=="derived" && $24=="reported" && $26=="unavailable")}' "$TMP/metrics" ||
  fail 'legacy extended report mislabels old fields'
cmp -s "$metrics_db" "$TMP/legacy" || fail 'read-only report migrated legacy history'
if FAIL_METRIC_MIGRATION=1 METRIC_COUNTER=2000 metrics_refresh 01 metrics_nvme /dev/test-nvme 2>"$TMP/error"; then
  fail 'failed legacy migration succeeded'
fi
grep -Fq 'Cannot migrate legacy SMART history' "$TMP/error" || fail 'missing migration failure diagnostic'
cmp -s "$metrics_db" "$TMP/legacy" || fail 'failed migration changed legacy history'
METRIC_COUNTER='18446744073709551615' metrics_refresh 01 metrics_nvme /dev/test-nvme
cut -f 1-13 "$metrics_db" | sed -n '1,2p' > "$TMP/migrated"
cmp -s "$TMP/migrated" "$TMP/legacy" || fail 'migration changed the legacy columns'
METRIC_COUNTER='18446744073709551616' metrics_refresh 02 metrics_nvme /dev/test-nvme-renamed
grep -Fq $'9444732965739290427392000\tderived\treported\tunavailable\t512000' "$TMP/metrics" || fail 'exact NVMe bytes or delta wrong'
METRIC_COUNTER='0' metrics_refresh 03 metrics_nvme /dev/test-nvme
grep -Fq $'\t0\tderived\treported\tunavailable\tunavailable' "$TMP/metrics" || fail 'reset inferred a delta or lost zero'
METRIC_COUNTER='2,000' metrics_refresh 04 metrics_nvme /dev/test-nvme
grep -Fq $'1024000000\tderived\treported\tunavailable\t1024000000' "$TMP/metrics" || fail 'reset did not establish new baseline'
METRIC_COUNTER='2,01' metrics_refresh 05 metrics_nvme /dev/test-nvme
grep -Fq $'nvme\tunavailable\tunavailable\tunavailable' "$TMP/metrics" || fail 'malformed NVMe grouping accepted'
METRIC_COUNTER='2001' metrics_refresh 06 metrics_nvme /dev/test-nvme
grep -Fq $'1024512000\tderived\treported\tunavailable\tunavailable' "$TMP/metrics" || fail 'delta crossed missing acquisition'
METRIC_COUNTER='2002' metrics_refresh 06 metrics_nvme /dev/test-nvme
grep -Fq $'1025024000\tderived\treported\tunavailable\tunavailable' "$TMP/metrics" || fail 'delta accepted identical timestamps'

METRIC_UNIT=lba metrics_refresh 07 metrics_sata /dev/test-sata
grep -Fq $'sata\tata_total_lbas_written\t262144\t4096\tata_percent_lifetime_remain\t084\tata_average_block_erase_count\t123\t1073741824\tderived\tderived\treported\tunavailable' "$TMP/metrics" ||
  { cat "$TMP/metrics"; fail 'SATA LBA conversion, wear provenance or erase counter incorrect'; }
METRIC_UNIT=mib metrics_refresh 08 metrics_sata /dev/test-sata
grep -Fq $'ata_host_writes_32mib\t3\t33554432\tata_percent_lifetime_remain\t084\tata_average_block_erase_count\t123\t100663296\tderived\tderived\treported\tunavailable' "$TMP/metrics" ||
  fail 'explicit MiB conversion or counter-source change incorrect'
metrics_refresh 09 metrics_sata /dev/test-sata
grep -Fq $'ata_total_lbas_written\t262144\tunavailable' "$TMP/metrics" || fail 'unknown LBA size dropped raw count'
metrics_refresh 10 ata /dev/test-hdd
grep -Fq $'ata\tunavailable\tunavailable\tunavailable' "$TMP/metrics" || fail 'HDD invented a write counter'
metrics_refresh 11 scsi_usb /dev/test-bridge
grep -Fq $'scsi\tunavailable\tunavailable\tunavailable' "$TMP/metrics" || fail 'USB bridge invented a write counter'
probes_before=$(wc -l < "$TMP/calls")
bash "$script" report --state-dir "$metrics_state" --format metrics-tsv > "$TMP/metrics"
[[ $(wc -l < "$TMP/calls") -eq $probes_before ]] || fail 'extended report probed hardware'
awk -F '\t' 'NF!=26 {exit 1}' "$TMP/metrics" || fail 'extended report has unstable column count'
bash "$script" report --state-dir "$metrics_state" --format tsv > "$TMP/metrics"
awk -F '\t' 'NF!=13 {exit 1}' "$TMP/metrics" || fail 'existing TSV format changed'

no_smart_path="$TMP/without-smart"
mkdir "$no_smart_path"
bash_path=$(command -v bash)
if PATH="$no_smart_path" "$bash_path" "$ROOT/disk-watch-health.sh" health --refresh --wake-ok \
  --device /dev/mock --state-dir "$TMP/without-smart-state" --format metrics-tsv > "$TMP/metrics" 2> "$TMP/error"; then
  fail 'extended refresh succeeded without smartctl'
fi
grep -Fq 'smartctl required only for live refresh' "$TMP/error" || fail 'missing smartctl diagnostic'
[[ ! -e "$TMP/without-smart-state" ]] || fail 'missing smartctl created state'

# CSV, JSONL and Prometheus textfile exports (#30): read-only renderings.
export_state="$TMP/export-state"; mkdir -p "$export_state/health"
{
  printf 'timestamp_utc\tdevice\tid\tmodel\thealth\ttemperature_c\tpower_on_hours\treallocated\tpending\tmedia_errors\tgb_written\twear_percent\tlast_test\n'
  printf '2026-11-30T09:00:01Z\t/dev/sda\tSN"1\t=Evil, "M"\\x\tpassed\t40\t100\t0\tunavailable\t0\t1.02\t12\tunavailable\n'
  printf '2026-12-01T00:00:00Z\t/dev/sdb\tWWN-2\tCtl\x01Model\tfailed\tunavailable\t5\t3\t2\t1\tunavailable\tunavailable\tcompleted_ok\n'
} > "$export_state/health/snapshots.tsv"
export_before=$(cksum < "$export_state/health/snapshots.tsv")
probes_before=$(wc -l < "$TMP/calls")
bash "$script" disks --state-dir "$export_state" --format csv > "$TMP/e.csv"
head -n 1 "$TMP/e.csv" | grep -Fe 'timestamp_utc,device,id,model,health' >/dev/null || fail 'CSV header missing'
grep -Fq '"SN""1","'"'"'=Evil, ""M""\x"' "$TMP/e.csv" || fail 'CSV quoting or formula neutralisation incorrect'
grep -Fq ',unavailable,0,1.02,12,' "$TMP/e.csv" || fail 'CSV did not keep literal unavailable'
bash "$script" disks --state-dir "$export_state" --format jsonl > "$TMP/e.jsonl"
[[ $(wc -l < "$TMP/e.jsonl") -eq 2 ]] || fail 'JSONL must have one object per disk'
grep -Fq '"id":"SN\"1","model":"=Evil, \"M\"\\x"' "$TMP/e.jsonl" || fail 'JSON escaping incorrect'
grep -Fq '"temperature_c":null' "$TMP/e.jsonl" || fail 'JSON unavailable not null'
grep -Fq 'Ctl\u0001Model' "$TMP/e.jsonl" || fail 'JSON control character not escaped'
grep -Fq '"pending":null,"media_errors":0' "$TMP/e.jsonl" || fail 'JSON missing value mistaken for zero'
bash "$script" history --state-dir "$export_state" --device WWN-2 --format jsonl | grep -Fe '"id":"WWN-2"' >/dev/null || fail 'history JSONL filter'
bash "$script" report --state-dir "$export_state" --since 2026-12-01 --format csv | awk 'END{exit NR!=2}' || fail 'report CSV since filter'
bash "$script" health --state-dir "$export_state" --format prometheus > "$TMP/e.prom"
grep -Fq 'disk_watch_smart_snapshot_timestamp_seconds{id="SN\"1",device="/dev/sda",model="=Evil, \"M\"\\x"} '1796029201 "$TMP/e.prom" || fail 'Prometheus timestamp or label escaping'
grep -Fq 'disk_watch_smart_health_passed{id="WWN-2",device="/dev/sdb",model="Ctl Model"} 0' "$TMP/e.prom" || fail 'Prometheus health gauge'
! grep -Fq 'disk_watch_smart_temperature_celsius{id="WWN-2"' "$TMP/e.prom" || fail 'Prometheus emitted unavailable as a value'
! grep -Fq 'disk_watch_smart_pending_sectors{id="SN' "$TMP/e.prom" || fail 'Prometheus emitted unavailable pending'
grep -Fq 'disk_watch_smart_pending_sectors{id="WWN-2",device="/dev/sdb",model="Ctl Model"} 2' "$TMP/e.prom" || fail 'Prometheus pending value'
[[ $(cksum < "$export_state/health/snapshots.tsv") == "$export_before" ]] || fail 'export modified history'
[[ $(wc -l < "$TMP/calls") -eq $probes_before ]] || fail 'export probed hardware'
# Invalid combinations and empty state.
for bad in "status --format csv" "history --device x --format prometheus" "report --format prometheus" "health --device /dev/x --refresh --wake-ok --format jsonl"; do
  # shellcheck disable=SC2086
  if bash "$script" $bad --state-dir "$export_state" >/dev/null 2>&1; then fail "export accepted invalid combination: $bad"; fi
done
bash "$script" disks --state-dir "$TMP/empty-export" --format csv | awk 'END{exit NR!=1}' || fail 'empty CSV should contain header only'
[[ -z $(bash "$script" disks --state-dir "$TMP/empty-export" --format jsonl) ]] || fail 'empty JSONL should be empty'
[[ ! -e "$TMP/empty-export" ]] || fail 'export created state'
echo 'PASS: CSV, JSONL and Prometheus exports (escaping, missing data, read-only)'

echo 'PASS: extended SMART metrics, exact large counters, legacy migration and reset-aware deltas'
echo 'PASS: offline cached health, explicit wake guard, SMART exit-bitmask acquisition errors, NVMe/ATA and SCSI/USB identity, history, filters, storage and row validation'
