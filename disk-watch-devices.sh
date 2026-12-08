#!/usr/bin/env bash
# Disk Watch device discovery (#23). Lists disks with persistent /dev/disk/by-id
# paths and what Disk Watch can safely do with each. Discovery reads only sysfs
# and udev symlinks; a SMART probe is a separate explicit opt-in.
set -euo pipefail
export LC_ALL=C
help() {
cat <<'HELP'
Usage: disk-watch.sh devices [--format text|tsv]
       disk-watch.sh devices --probe --device /dev/PATH --wake-ok
  (no option)   List disks from sysfs and /dev/disk/by-id. No disk is contacted.
  --probe       Ask one disk which SMART features it supports (smartctl -n standby
                first; a disk reported in standby is not woken). Needs --wake-ok,
                because USB bridges that ignore the standby check will spin up.
Options:
  --device PATH   Disk to probe; prefer /dev/disk/by-id/...
  --config FILE   Config providing WAKE_POLICY (default /etc/disk-watch.conf)
  --state-dir DIR State directory used to match saved disk IDs
  --format        text (default) or tsv for the list
HELP
}
sysfs=${DISK_WATCH_SYSFS_ROOT:-/sys}   # test hooks: fixture roots
devroot=${DISK_WATCH_DEV_ROOT:-/dev}
state=${DISK_WATCH_STATE_DIR:-/var/lib/disk-watch}
format=text probe=0 wake=0 device='' config_file=''
while (($#)); do
  case $1 in
    --help|-h) help; exit 0 ;;
    --device|--config|--state-dir|--format)
      (($# >= 2)) && [[ -n $2 ]] || { echo "Missing value: $1" >&2; exit 2; }
      case $1 in --device) device=$2;; --config) config_file=$2;; --state-dir) state=$2;; --format) format=$2;; esac
      shift 2 ;;
    --probe) probe=1; shift ;;
    --wake-ok) wake=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ $format == text || $format == tsv ]] || { echo 'Use --format text|tsv' >&2; exit 2; }
health_helper="$(dirname "${BASH_SOURCE[0]}")/disk-watch-health.sh"
policy_for() {
  local args=(policy --device "$1" --state-dir "$state") out line p
  [[ -z $config_file ]] || args+=(--config "$config_file")
  out=$(bash "$health_helper" "${args[@]}" 2>/dev/null) || { echo unknown; return; }
  line=$(grep -F "Effective policy for $1: " <<<"$out" | tail -n 1 || true)
  p=${line#"Effective policy for $1: "}; p=${p%% *}
  [[ $p =~ ^(never-wake|allow-wake-on-demand|allow-scheduled)$ ]] && echo "$p" || echo unknown
}
rd() { [[ -r $1 ]] && { tr -s ' \t\n' ' ' < "$1" | sed 's/^ //; s/ $//'; } || true; }

if ((!probe)); then
  ((wake == 0)) && [[ -z $device ]] || { echo '--device and --wake-ok are only valid with --probe' >&2; exit 2; }
  # Persistent names per kernel disk. Preference: model/serial names, then WWN/EUI.
  declare -A byid=()
  if [[ -d $devroot/disk/by-id ]]; then
    while IFS= read -r link; do
      name=${link##*/}
      [[ $name != *-part[0-9]* ]] || continue
      target=$(readlink -f -- "$link" 2>/dev/null || true); kname=${target##*/}
      [[ -n $kname ]] || continue
      case $name in ata-*|nvme-[!e]*|usb-*|scsi-S*) rank=1;; nvme-eui.*|wwn-*) rank=2;; *) rank=3;; esac
      cur=${byid[$kname]-}
      if [[ -z $cur || $rank < ${cur%%:*} || ( $rank == "${cur%%:*}" && $name < ${cur#*:} ) ]]; then byid[$kname]="$rank:$name"; fi
    done < <(find "$devroot/disk/by-id" -mindepth 1 -maxdepth 1 -type l 2>/dev/null | sort)
  fi
  rows=''
  for b in "$sysfs"/block/*; do
    [[ -e $b ]] || continue
    k=${b##*/}
    case $k in sd*|nvme*n*|hd*|vd*|xvd*|mmcblk[0-9]*) ;; *) continue;; esac
    [[ $k != *boot* && $k != *rpmb ]] || continue
    real=$(readlink -f -- "$b" 2>/dev/null || echo "$b")
    case $real in */usb[0-9]*) bus=usb;; */nvme/*) bus=nvme;; */ata[0-9]*) bus=sata;; */virtio*) bus=virtio;; */mmc_host/*) bus=mmc;; *) bus=unknown;; esac
    model=$(rd "$b/device/model"); serial=$(rd "$b/device/serial")
    [[ -n $model ]] || model=unavailable
    rot=$(rd "$b/queue/rotational"); case $rot in 1) media=hdd;; 0) media=ssd;; *) media=unknown;; esac
    path=unavailable
    if [[ -n ${byid[$k]-} ]]; then path="/dev/disk/by-id/${byid[$k]#*:}"; fi
    if [[ $path == unavailable ]]; then pol=$(policy_for "/dev/$k"); else pol=$(policy_for "$path"); fi
    # What the bus allows, without asking the disk. USB = bridge-dependent, never "safe".
    case $bus in
      nvme) smart=yes; standby='not applicable (NVMe power states)';;
      sata) smart=yes; standby='usually supported (ATA CHECK POWER MODE)';;
      usb) smart='depends on bridge (SAT pass-through)'; standby='unknown: many bridges ignore it, a SMART read may spin the disk up';;
      virtio|mmc) smart=no; standby='not applicable';;
      *) smart=unknown; standby=unknown;;
    esac
    rows+="/dev/$k"$'\t'"$path"$'\t'"$bus"$'\t'"$media"$'\t'"$model"$'\t'"${serial:-unavailable}"$'\t'"$pol"$'\t'"$smart"$'\t'"$standby"$'\n'
  done
  if [[ $format == tsv ]]; then
    printf 'kernel\tpersistent_path\tbus\tmedia\tmodel\tserial\twake_policy\tsmart\tstandby_check\n'
    printf '%s' "$rows"; exit 0
  fi
  [[ -n $rows ]] || { echo 'No disks found in sysfs.'; exit 0; }
  while IFS=$'\t' read -r k path bus media model serial pol smart standby; do
    echo "$k  $model ($bus, $media)"
    if [[ $path != unavailable ]]; then echo "  Use in config:  $path"
    else echo "  Use in config:  no /dev/disk/by-id link; $k can change after a reboot, so do not use it in WAKE_POLICY or SELFTEST_SCHEDULE"; fi
    echo "  Serial:         $serial"
    echo "  Wake policy:    $pol"
    echo "  SMART:          $smart"
    echo "  Standby check:  $standby"
    if [[ $bus == usb && $pol != never-wake ]]; then
      if [[ $path != unavailable ]]; then echo "  Advice:         if this disk should stay asleep, set WAKE_POLICY[\"$path\"]=never-wake"
      else echo "  Advice:         if this disk should stay asleep, protect it by its saved serial or a stable udev path; never by $k"; fi
    fi
    echo
  done <<<"${rows%$'\n'}"
  echo 'Nothing above contacted a disk. Feature details: disk-watch.sh devices --probe --device PATH --wake-ok'
  exit 0
fi

# ---- --probe: one explicit disk, fail-safe interpretation.
[[ $device == /dev/* && $device != *$'\n'* && $device != *'//'* && ! $device =~ (^|/)\.\.?(/|$) ]] || { echo 'Explicit /dev/... path required' >&2; exit 2; }
((wake)) || { echo "Probing $device needs --wake-ok: a bridge that ignores the standby check spins the disk up" >&2; exit 2; }
pol=$(policy_for "$device")
case $pol in
  never-wake) echo "Refusing probe of $device: wake policy is never-wake; no smartctl was run" >&2; exit 3 ;;
  unknown) echo 'Wake policy cannot be evaluated; refusing probe (no smartctl was run)' >&2; exit 1 ;;
esac
command -v smartctl >/dev/null || { echo 'smartctl (smartmontools) is required for --probe' >&2; exit 1; }
rc=0; raw=$(smartctl -n standby -i -c -- "$device" 2>&1) || rc=$?
# Power-state check, fail-safe: only an explicit answer counts as supported.
if grep -Eq 'Device is in (STANDBY|SLEEP)' <<<"$raw"; then
  echo "$device: in standby; not woken. Power-state check: supported (the drive answered standby)."
  echo 'Probe again while the disk is active to see its SMART features.'
  exit 0
fi
if grep -Eiq 'CHECK POWER MODE not implemented|ignoring -n option|no ATA CHECK POWER STATUS' <<<"$raw"; then
  power='UNSUPPORTED: the bridge or drive ignores the standby check; any SMART read can spin it up'
elif grep -Eq '^Power mode (is|was):[[:space:]]*(ACTIVE|IDLE)' <<<"$raw"; then
  power='supported (drive reported its power mode; behind a USB bridge this is not proof that SMART reads leave it asleep)'
elif grep -Eq '^NVMe Version|^Optional Admin Commands' <<<"$raw"; then
  power='not applicable (NVMe power states)'
else
  power='unknown: no power mode reported, treat as unsupported'
fi
if ((rc & 3)); then
  echo "$device: smartctl could not open or identify the disk (exit mask $rc)."
  echo "Power-state check: $power"
  echo 'SMART: unavailable (for USB disks try smartctl -d sat; Disk Watch does not guess a device type)'
  exit 1
fi
serial=$(awk -F: 'tolower($1) ~ /^[[:space:]]*serial[[:space:]]+number/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}' <<<"$raw")
wwn=$(awk -F: 'tolower($1) ~ /wwn[[:space:]]+device[[:space:]]+id/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' <<<"$raw")
model=$(awk -F: '/^(Device Model|Model Number|Product):/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}' <<<"$raw")
if grep -Eq '^SMART support is:[[:space:]]*Enabled|^SMART/Health Information|^NVMe Version' <<<"$raw"; then smart=available
elif grep -Eq '^SMART support is:[[:space:]]*Disabled' <<<"$raw"; then smart='disabled on the drive'
elif grep -Eq '^SMART support is:[[:space:]]*Unavailable' <<<"$raw"; then smart=unavailable
else smart=unknown; fi
if grep -Eq '^[[:space:]]*Self-test supported\.|^Optional Admin Commands.*Self_Test' <<<"$raw"; then selftest=supported
elif grep -Eq '^[[:space:]]*No Self-test supported\.' <<<"$raw"; then selftest='not supported'
else selftest=unknown; fi
echo "Device:            $device"
echo "Model:             ${model:-unavailable}"
echo "Serial:            ${serial:-unavailable}"
echo "WWN:               ${wwn:-unavailable}"
echo "Wake policy:       $pol"
echo "SMART:             $smart"
echo "Self-tests:        $selftest"
echo "Power-state check: $power"
if [[ $power == UNSUPPORTED* || $power == unknown* ]]; then
  echo "Advice: do not let anything poll this disk if it should sleep: WAKE_POLICY[\"$device\"]=never-wake, and no -n standby rule in smartd.conf will protect it."
fi
[[ -n $serial || -n $wwn ]] || echo 'Warning: no serial or WWN; Disk Watch cannot track this disk across reboots and refuses self-tests on it.'
