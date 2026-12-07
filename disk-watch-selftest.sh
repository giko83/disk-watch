#!/usr/bin/env bash
# Disk Watch SMART self-tests on demand (#19). Only the non-destructive
# firmware self-tests "short" and "long" are ever requested from smartctl.
set -euo pipefail
export LC_ALL=C
help() {
cat <<'HELP'
Usage: disk-watch.sh smart-test start --device /dev/PATH --type short|long --wake-ok [--yes]
  start              Check the disk, show what would run, and start the self-test with --yes
Options:
  --device PATH      Explicit /dev path; prefer /dev/disk/by-id/...
  --type short|long  Firmware self-test kind. Both are read-only for user data.
  --wake-ok          Required: checking and testing may spin up a sleeping disk
  --yes              Start the test; without it only the preview is shown
  --config FILE      Config providing WAKE_POLICY (default /etc/disk-watch.conf)
  --state-dir DIR    Override state storage (self-test log in DIR/selftest/log.tsv)
Never runs write tests, offline scans, selective tests or anything that changes data.
A disk with wake policy never-wake is refused before smartctl runs.
HELP
}
(($#)) || { help >&2; exit 2; }
action=$1; shift
case $action in start) ;; --help|-h) help; exit 0;; *) help >&2; exit 2;; esac
state=${DISK_WATCH_STATE_DIR:-/var/lib/disk-watch}
device='' type='' wake=0 yes=0 config_file=''
while (($#)); do
  case $1 in
    --help|-h) help; exit 0 ;;
    --device|--type|--config|--state-dir)
      (($# >= 2)) && [[ -n $2 ]] || { echo "Missing value: $1" >&2; exit 2; }
      case $1 in --device) device=$2;; --type) type=$2;; --config) config_file=$2;; --state-dir) state=$2;; esac
      shift 2 ;;
    --wake-ok) wake=1; shift ;;
    --yes) yes=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
# Allowlist: these are the only values ever passed to smartctl -t.
case $type in short|long) ;; *) echo 'Use --type short|long' >&2; exit 2;; esac
[[ $device == /dev/* && $device != *$'\n'* && $device != *$'\t'* &&
   $device != *'//'* && ! $device =~ (^|/)\.\.?(/|$) ]] || { echo 'Explicit /dev/... path required' >&2; exit 2; }
((wake)) || { echo "Self-test of $device needs --wake-ok: checking and testing may spin up a sleeping disk" >&2; exit 2; }

# Wake policy (#28) is evaluated by the health helper so both share one implementation.
health_helper="$(dirname "${BASH_SOURCE[0]}")/disk-watch-health.sh"
policy_args=(policy --device "$device" --state-dir "$state")
[[ -z $config_file ]] || policy_args+=(--config "$config_file")
policy_out=$(bash "$health_helper" "${policy_args[@]}" 2>&1) || {
  echo 'Wake policy cannot be evaluated; refusing self-test (no smartctl was run)' >&2; exit 1; }
policy_line=$(grep -F "Effective policy for $device: " <<<"$policy_out" | tail -n 1 || true)
policy=${policy_line#"Effective policy for $device: "}; policy=${policy%% *}
[[ $policy =~ ^(never-wake|allow-wake-on-demand|allow-scheduled)$ ]] || {
  echo 'Wake policy cannot be evaluated; refusing self-test (no smartctl was run)' >&2; exit 1; }
if [[ $policy == never-wake ]]; then
  echo "Refusing self-test of $device: wake policy is never-wake; no smartctl was run" >&2
  exit 3
fi
command -v smartctl >/dev/null || { echo 'smartctl (smartmontools) is required for self-tests' >&2; exit 1; }

# Private log and lock; refuse symlinked or hard-linked targets before any disk access.
dir="$state/selftest" log="$state/selftest/log.tsv" lock="$state/selftest/.lock"
log_header=$'timestamp_utc\tdevice\tid\tmodel\ttype\tevent\tdetail'
single_regular() { [[ ! -L $1 ]] && { [[ ! -e $1 ]] || { [[ -f $1 ]] && [[ $(stat -c %h -- "$1") == 1 ]]; }; }; }
targets_safe() { [[ ! -L $state && ! -L $dir ]] && { [[ ! -e $dir ]] || [[ -d $dir ]]; } && single_regular "$log" && single_regular "$lock"; }
targets_safe || { echo 'Unsafe self-test storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
if [[ -s $log ]]; then
  IFS= read -r first < "$log" || true
  [[ $first == "$log_header" ]] || { echo 'Incompatible self-test log header; refusing to append' >&2; exit 1; }
fi
umask 077
mkdir -p -- "$dir"
targets_safe || { echo 'Unsafe self-test storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
# One self-test command at a time on this host: no two starts can race on a drive.
exec 9>>"$lock"
flock -n 9 || { echo 'Another self-test command is running; try again later' >&2; exit 1; }

echo "SMART check of $device may wake the disk" >&2
probe_status=0
raw=$(smartctl -i -c -l selftest -- "$device" 2>&1) || probe_status=$?
if ((probe_status & 3)); then
  echo "Cannot identify $device (smartctl exit mask $probe_status); no self-test started" >&2
  exit 1
fi
model=$(awk -F: '/^(Device Model|Model Number|Product):/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}' <<<"$raw")
# Same identity rules as health snapshots: serial first, then a full WWN; never a /dev path.
serial=$(awk -F: 'tolower($1) ~ /^[[:space:]]*serial[[:space:]]+number[[:space:]]*$/ {sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2); s=tolower($2); compact=s; gsub(/[-:._\/[:space:]]/, "", compact); if (s=="unknown" || s=="unavailable" || s=="none" || s=="n/a" || s=="not available" || s=="not specified" || s=="to be filled by o.e.m." || compact ~ /^0+$/ || compact ~ /^f+$/) exit; print $2; exit}' <<<"$raw")
wwn=$(awk -F: 'tolower($1) ~ /^[[:space:]]*(lu[[:space:]]+)?wwn[[:space:]]+device[[:space:]]+id[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); if (length($2)==16 && $2 ~ /^[[:xdigit:]]+$/ && $2 !~ /^0+$/ && tolower($2) !~ /^f+$/) {print tolower($2); exit}}' <<<"$raw")
id=''
if [[ -n $serial ]]; then id=$serial; elif [[ -n $wwn ]]; then id="wwn:$wwn"; fi
[[ -n $id ]] || { echo "Refusing self-test of $device: no reliable serial or WWN, so results could not be tied to this disk" >&2; exit 1; }

# Capability: ATA reports "Self-test supported." among SMART capabilities,
# NVMe lists Self_Test among optional admin commands. Anything else is refused.
kind=unknown
if grep -Eq '^(NVMe Version|Optional Admin Commands)' <<<"$raw"; then kind=nvme
elif grep -Eq '^(ATA Version is|SATA Version is|Offline data collection)' <<<"$raw"; then kind=ata
fi
supported=0
case $kind in
  ata) grep -Eq '^[[:space:]]*Self-test supported\.' <<<"$raw" && supported=1 ;;
  nvme) grep -Eq '^Optional Admin Commands.*Self_Test' <<<"$raw" && supported=1 ;;
esac
if ((!supported)); then
  case $kind in
    unknown) echo "Refusing self-test of $device: interface not recognised as ATA/SATA or NVMe (SCSI and USB bridges without SAT pass-through cannot be checked safely)" >&2 ;;
    *) echo "Refusing self-test of $device ($id): the drive does not report $kind self-test support" >&2 ;;
  esac
  exit 1
fi
if grep -Eq '^SMART support is:[[:space:]]*Disabled' <<<"$raw"; then
  echo "Refusing self-test of $device ($id): SMART is disabled on the drive (enable it with smartctl -s on first)" >&2; exit 1
fi
if grep -Eiq 'self-test routine in progress|^Self-test status:.*in progress|^Current self-test:|% of test remaining' <<<"$raw"; then
  echo "Refusing self-test of $device ($id): a self-test is already in progress; starting another would abort it" >&2; exit 1
fi
# ATA prints the drive's own estimate on the line after the routine name.
minutes=$(awk -v t="$type" '
  (t=="short" && /^Short self-test routine/) || (t=="long" && /^Extended self-test routine/) {grab=1; next}
  grab && /recommended polling time/ {if (match($0, /\([[:space:]]*[0-9]+\)/)) {v=substr($0,RSTART+1,RLENGTH-2); gsub(/[[:space:]]/,"",v); print v}; exit}
' <<<"$raw")
duration=${minutes:+about $minutes minutes (drive estimate)}
[[ -n $duration ]] || duration='not reported by the drive'

echo "Disk:     $device"
echo "ID:       $id (${model:-model unavailable})"
echo "Test:     $type (non-destructive firmware self-test; data is not modified)"
echo "Duration: $duration"
echo "Policy:   $policy. The disk stays awake for the whole test; performance may drop and a USB disk must stay connected."
if ((!yes)); then
  echo 'Nothing started. Re-run with --yes to start this self-test.'
  exit 0
fi

stamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }
clean() { local v=${1//[$'\t\n\r']/ }; printf '%s' "${v:0:180}"; }
record() { # event detail
  targets_safe || { echo 'Unsafe self-test storage path; result not logged' >&2; return 1; }
  [[ -s $log ]] || printf '%s\n' "$log_header" > "$log"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(stamp)" "$(clean "$device")" "$(clean "$id")" "$(clean "${model:-unavailable}")" "$type" "$1" "$(clean "$2")" >> "$log"
  chmod 600 -- "$log"
}
start_status=0
out=$(smartctl -t "$type" -- "$device" 2>&1) || start_status=$?
if ((start_status & 7)); then
  record start_failed "smartctl exit mask $start_status" || true
  echo "smartctl could not start the $type self-test on $device (exit mask $start_status):" >&2
  tail -n 5 <<<"$out" >&2
  exit 1
fi
record started "${minutes:+expected_minutes=$minutes}"
echo "Started $type self-test on $id. Results appear in the drive's self-test log (smartctl -l selftest $device)."
