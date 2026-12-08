#!/usr/bin/env bash
# Disk Watch read-only cached disk reports. SMART collection is explicit opt-in.
set -euo pipefail
export LC_ALL=C
help() {
cat <<'HELP'
Usage: disk-watch.sh status|disks|health|history|report|policy [options]
  status                         Cached journal and SMART summary
  disks                          Last saved health reading per disk
  health                         Same as disks; accepts --refresh
  history --device SERIAL|PATH   Saved SMART readings for one disk
  report [--since YYYY-MM-DD]    Saved readings since date
Options:
  --state-dir DIR    Override state storage
  --format text|tsv|metrics-tsv|csv|jsonl|prometheus
                     Text, TSV, extended metrics, or read-only offline exports
  --device ID        Explicit /dev path for refresh, or cached path/serial filter
  --refresh          Save a fresh SMART snapshot (health only)
  --wake-ok          Required with --refresh: SMART may spin up sleeping disks
  --scheduled        Refresh on behalf of a scheduler; only for disks with wake policy allow-scheduled
  policy [--device PATH] [--diagnose]  Show wake policy (never-wake|allow-wake-on-demand|allow-scheduled)
  --config FILE      Config providing WAKE_POLICY (default /etc/disk-watch.conf)
  --retain-per-disk N  Opt-in retention on refresh: keep newest N rows per ID (1..999999)
Reading existing reports never calls smartctl, journalctl or any disk device.
HELP
}
(($#)) || { help >&2; exit 2; }
action=$1; shift
case $action in status|disks|health|history|report|policy) ;; *) help >&2; exit 2;; esac
state=${DISK_WATCH_STATE_DIR:-/var/lib/disk-watch}
format=text device='' since='' refresh=0 wake=0 scheduled=0 diagnose=0 config_file='' retain=0 retain_set=0
while (($#)); do
 case $1 in
  --help|-h) help; exit 0 ;;
  --state-dir|--format|--device|--since|--retain-per-disk|--config)
    key=$1
    (($# >= 2)) && [[ -n $2 ]] || { echo "Missing value: $key" >&2; exit 2; }
    case $key in
      --state-dir) state=$2;; --format) format=$2;; --device) device=$2;; --since) since=$2;;
      --retain-per-disk) retain=$2; retain_set=1;; --config) config_file=$2;;
    esac
    shift 2;;
  --refresh) refresh=1; shift;;
  --wake-ok) wake=1; shift;;
  --scheduled) scheduled=1; shift;;
  --diagnose) diagnose=1; shift;;
  *) echo "Unknown option: $1" >&2; exit 2;;
 esac
done
case $format in text|tsv|metrics-tsv|csv|jsonl|prometheus) ;; *)
  echo 'Use --format text|tsv|metrics-tsv|csv|jsonl|prometheus' >&2; exit 2;; esac
[[ $format != metrics-tsv || $action != status ]] || {
  echo 'Extended SMART metrics require disks, health, history or report' >&2; exit 2;
}
[[ -z $since || ( $action == report && $since =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ) ]] || { echo 'Use report --since YYYY-MM-DD' >&2; exit 2; }
[[ -z $device || $action == history || $action == health || $action == policy ]] || { echo 'Only health/history/policy accept --device' >&2; exit 2; }
[[ $action != history || -n $device ]] || { echo 'history requires --device' >&2; exit 2; }
if ((retain_set)); then
  [[ $retain =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'Use --retain-per-disk N with an integer from 1 to 999999' >&2; exit 2; }
  [[ $action == health && $refresh == 1 && $wake == 1 && $scheduled == 0 && -n $device ]] || {
    echo '--retain-per-disk requires health --device /dev/DEVICE --refresh --wake-ok' >&2; exit 2;
  }
fi
# Read-only exports (#30): render the extended metrics stream; nothing is
# written, installed or sent, and smartctl/journalctl are never called.
if [[ $format == csv || $format == jsonl || $format == prometheus ]]; then
  [[ $action != status && $action != policy && $refresh == 0 && $wake == 0 && $scheduled == 0 ]] || {
    echo "--format $format is a read-only export for disks, health, history or report" >&2; exit 2;
  }
  [[ $format != prometheus || $action == disks || $action == health ]] || {
    echo 'Prometheus textfile export supports only disks or health (latest reading per disk)' >&2; exit 2;
  }
  export_awk='
    function esc_json(v,   o,i,c,n) {
      o=""
      for (i=1;i<=length(v);i++) {
        c=substr(v,i,1)
        if (c=="\\") o=o "\\\\"; else if (c=="\"") o=o "\\\""
        else if (c ~ /[[:cntrl:]]/) o=o sprintf("\\u%04x", ord[c])
        else o=o c
      }
      return o
    }
    function esc_label(v,   o,i,c) {
      o=""
      for (i=1;i<=length(v);i++) {
        c=substr(v,i,1)
        if (c=="\\") o=o "\\\\"; else if (c=="\"") o=o "\\\""; else if (c ~ /[[:cntrl:]]/) o=o " "; else o=o c
      }
      return o
    }
    function csv_cell(v, col) {
      # Neutralise spreadsheet formula injection from device-supplied text.
      if (textcol[col] && v ~ /^[=+@\t-]/) v="\047" v
      if (v ~ /[",\r\n]/ || v ~ /^[ ]|[ ]$/) { gsub(/"/, "\"\"", v); v="\"" v "\"" }
      return v
    }
    function epoch(ts,   y,m,d,h,mi,sec,era,yoe,doy,doe,days) {
      y=substr(ts,1,4)+0; m=substr(ts,6,2)+0; d=substr(ts,9,2)+0
      h=substr(ts,12,2)+0; mi=substr(ts,15,2)+0; sec=substr(ts,18,2)+0
      if (m<=2) y--
      era=int(y/400); yoe=y-era*400
      doy=int((153*(m+(m>2?-3:9))+2)/5)+d-1
      doe=yoe*365+int(yoe/4)-int(yoe/100)+doy
      days=era*146097+doe-719468
      return days*86400+h*3600+mi*60+sec
    }
    function metric(name, help, col, row,   v) {
      v=row[col]
      if (v=="unavailable" || v !~ /^[0-9]+(\.[0-9]+)?$/) return
      if (!(name in seen)) { printf "# HELP %s %s\n# TYPE %s gauge\n", name, help, name; seen[name]=1 }
      printf "%s{%s} %s\n", name, labels, v
    }
    BEGIN {
      OFS=","; fmt=ENVIRON["EXPORT_FORMAT"]
      for (k=1;k<32;k++) ord[sprintf("%c",k)]=k; ord[sprintf("%c",127)]=127
      split("device id model health last_test interface write_counter wear_counter erase_counter write_provenance wear_provenance erase_provenance timestamp_utc", t, " ")
      for (k in t) textcol[t[k]]=1
      split("temperature_c power_on_hours reallocated pending media_errors gb_written wear_percent write_raw bytes_per_unit wear_raw erase_raw write_bytes write_delta_bytes", nn, " ")
      for (k in nn) numcol[nn[k]]=1
    }
    NR==1 { for (i=1;i<=NF;i++) name[i]=$i; n=NF
      if (fmt=="csv") { line=""; for (i=1;i<=n;i++) line=line (i>1?",":"") name[i]; print line }
      if (fmt=="prometheus") print "# Disk Watch textfile export; unavailable values are omitted, never zero."
      next }
    fmt=="csv" { line=""; for (i=1;i<=n;i++) { line=line (i>1?",":"") csv_cell($i, name[i]) } print line }
    fmt=="jsonl" {
      line="{"
      for (i=1;i<=n;i++) {
        v=$i
        if (v=="unavailable") out="null"
        else if ((name[i] in numcol) && v ~ /^[0-9]+(\.[0-9]+)?$/ && length(v)<=15) out=v
        else out="\"" esc_json(v) "\""
        line=line (i>1?",":"") "\"" name[i] "\":" out
      }
      print line "}"
    }
    fmt=="prometheus" {
      for (i=1;i<=n;i++) row[name[i]]=$i
      labels="id=\"" esc_label(row["id"]) "\",device=\"" esc_label(row["device"]) "\",model=\"" esc_label(row["model"]) "\""
      if (row["timestamp_utc"] ~ /^[0-9][0-9][0-9][0-9]-/) {
        if (!("disk_watch_smart_snapshot_timestamp_seconds" in seen)) { print "# HELP disk_watch_smart_snapshot_timestamp_seconds UTC time of the saved SMART snapshot\n# TYPE disk_watch_smart_snapshot_timestamp_seconds gauge"; seen["disk_watch_smart_snapshot_timestamp_seconds"]=1 }
        printf "disk_watch_smart_snapshot_timestamp_seconds{%s} %d\n", labels, epoch(row["timestamp_utc"])
      }
      if (row["health"]=="passed" || row["health"]=="failed") {
        if (!("disk_watch_smart_health_passed" in seen)) { print "# HELP disk_watch_smart_health_passed 1 if firmware overall SMART assessment passed, 0 if failed; not a reliability guarantee\n# TYPE disk_watch_smart_health_passed gauge"; seen["disk_watch_smart_health_passed"]=1 }
        printf "disk_watch_smart_health_passed{%s} %d\n", labels, (row["health"]=="passed")
      }
      metric("disk_watch_smart_temperature_celsius", "Reported temperature", "temperature_c", row)
      metric("disk_watch_smart_power_on_hours", "Reported power-on hours", "power_on_hours", row)
      metric("disk_watch_smart_reallocated_sectors", "Reported reallocated sectors", "reallocated", row)
      metric("disk_watch_smart_pending_sectors", "Reported pending sectors", "pending", row)
      metric("disk_watch_smart_media_errors", "Reported media errors", "media_errors", row)
      metric("disk_watch_smart_wear_percent", "Reported or derived wear percentage", "wear_percent", row)
      metric("disk_watch_smart_written_bytes", "Derived total bytes written", "write_bytes", row)
    }'
  export_args=("$action" --format metrics-tsv --state-dir "$state")
  [[ -z $device ]] || export_args+=(--device "$device")
  [[ -z $since ]] || export_args+=(--since "$since")
  EXPORT_FORMAT=$format
  export EXPORT_FORMAT
  bash "${BASH_SOURCE[0]}" "${export_args[@]}" | awk -F '\t' "$export_awk"
  exit
fi
if ((refresh || wake || scheduled)); then
  [[ $action == health && $refresh == 1 && ( $wake == 1 || $scheduled == 1 ) && ! ( $wake == 1 && $scheduled == 1 ) && -n $device ]] || {
    echo 'Live read requires health --device /dev/DEVICE --refresh with --wake-ok (on demand) or --scheduled (scheduler, allow-scheduled disks only)' >&2; exit 2;
  }
fi
[[ $diagnose == 0 || $action == policy ]] || { echo '--diagnose is only valid with policy' >&2; exit 2; }
[[ $action != policy || $refresh == 0 ]] || { echo 'policy never reads a disk' >&2; exit 2; }
db="$state/health/snapshots.tsv"
# Degradation counters for the quality score (#106), one row per saved snapshot.
counters_db="$state/health/counters.tsv"
counters_header=$'timestamp_utc\tid\tdevice\thealth\tpower_on_hours\tpower_cycles\treallocated\treported_uncorrect\tcommand_timeout\tpending\toffline_uncorrectable\tudma_crc_errors\tmedia_errors\tavailable_spare\tspare_threshold\tcritical_warning\twear_percent\twritten_gb'
counters_header_safe() {
  [[ -s $counters_db ]] || return 0
  local first; IFS= read -r first < "$counters_db" || return 1
  [[ $first == "$counters_header" ]] && [[ $(tail -c 1 -- "$counters_db"; printf .) == $'\n.' ]]
}

# ---- Wake policy (#28). Config is read in a subshell; its content is never printed.
declare -A WAKE_POLICY=()
WAKE_POLICY_DEFAULT=allow-wake-on-demand
load_wake_policy() {
  local cfg=${config_file:-${DISK_WATCH_CONFIG:-/etc/disk-watch.conf}} out key
  if [[ ! -e $cfg ]]; then
    [[ -z $config_file && -z ${DISK_WATCH_CONFIG:-} ]] && return 0
    echo "Missing config: $cfg" >&2; return 1
  fi
  [[ -r $cfg ]] || { echo "Cannot read config: $cfg" >&2; return 1; }
  out=$(bash -c 'declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=(); WAKE_POLICY_DEFAULT=; source "$1" >/dev/null 2>&1 </dev/null || exit 1
                 declare -p WAKE_POLICY; printf "WAKE_POLICY_DEFAULT=%q\n" "$WAKE_POLICY_DEFAULT"' _ "$cfg") || {
    echo "Cannot evaluate wake policy from $cfg" >&2; return 1; }
  eval "${out/declare -A/declare -gA}"
  [[ -n $WAKE_POLICY_DEFAULT ]] || WAKE_POLICY_DEFAULT=allow-wake-on-demand
  [[ $WAKE_POLICY_DEFAULT =~ ^(never-wake|allow-wake-on-demand|allow-scheduled)$ ]] || { echo "Invalid WAKE_POLICY_DEFAULT: $WAKE_POLICY_DEFAULT" >&2; return 1; }
  for key in "${!WAKE_POLICY[@]}"; do
    [[ ${WAKE_POLICY[$key]} =~ ^(never-wake|allow-wake-on-demand|allow-scheduled)$ ]] || { echo "Invalid wake policy for a configured disk: ${WAKE_POLICY[$key]}" >&2; return 1; }
  done
}
policy_rank() { case $1 in never-wake) echo 0;; allow-wake-on-demand) echo 1;; *) echo 2;; esac; }
# Sets eff_policy/eff_source. Matches /dev paths (symlinks resolved) and saved IDs
# of snapshots recorded for that path; the strictest matching policy wins.
effective_policy() {
  local dev=$1 res key k id sdev p
  res=$(readlink -f -- "$dev" 2>/dev/null || printf '%s' "$dev")
  eff_policy=$WAKE_POLICY_DEFAULT; eff_source='default'
  local best=-1
  consider() {
    local r; r=$(policy_rank "$1")
    if ((best < 0 || r < best)); then best=$r; eff_policy=$1; eff_source=$2; fi
  }
  for key in "${!WAKE_POLICY[@]}"; do
    [[ $key == /* ]] || continue
    k=$(readlink -f -- "$key" 2>/dev/null || printf '%s' "$key")
    [[ $k == "$res" || $key == "$dev" ]] && consider "${WAKE_POLICY[$key]}" "WAKE_POLICY[$key]"
  done
  if [[ -s $db ]]; then
    while IFS=$'\t' read -r sdev id; do
      [[ -n ${WAKE_POLICY[$id]+x} ]] || continue
      k=$(readlink -f -- "$sdev" 2>/dev/null || printf '%s' "$sdev")
      [[ $k == "$res" || $sdev == "$dev" ]] && consider "${WAKE_POLICY[$id]}" "WAKE_POLICY[$id] via saved snapshot"
    done < <(awk -F '\t' 'NR>1 && NF>=13 {print $2 "\t" $3}' "$db" | sort -u)
  fi
  return 0
}
if [[ $action == policy ]]; then
  load_wake_policy || exit 1
  echo "Default wake policy: $WAKE_POLICY_DEFAULT"
  if ((${#WAKE_POLICY[@]})); then
    echo 'Configured per-disk policies:'
    for key in $(printf '%s\n' "${!WAKE_POLICY[@]}" | sort); do
      printf '  %s = %s\n' "$key" "${WAKE_POLICY[$key]}"
      [[ ! $key =~ ^/dev/(sd[a-z]+|hd[a-z]+|vd[a-z]+|nvme[0-9]+n[0-9]+)$ ]] ||
        echo "    Warning: $key is a kernel name that can point to another disk after a reboot; use its /dev/disk/by-id path (see: disk-watch.sh devices)"
    done
  else echo 'Configured per-disk policies: none'; fi
  if [[ -n $device ]]; then effective_policy "$device"; echo "Effective policy for $device: $eff_policy (source: $eff_source)"; fi
  echo 'never-wake: no SMART read of the disk is ever started by Disk Watch. allow-wake-on-demand: only an explicit health --refresh --wake-ok. allow-scheduled: also --scheduled refreshes.'
  if ((diagnose)); then
    echo 'Diagnosis from the existing smartd log (no disk is contacted):'
    if ! command -v journalctl >/dev/null 2>&1; then echo '  journalctl unavailable; nothing to diagnose'
    else
      found=$(journalctl -u smartmontools -u smartd -b --no-pager 2>/dev/null | sed -n 's/.*Device: \(\/dev\/[A-Za-z0-9_\/-]*\).*no ATA CHECK POWER STATUS support.*/\1/p' | sort -u || true)
      if [[ -z $found ]]; then echo '  No "no ATA CHECK POWER STATUS support" message found in this boot (absence is not proof of safe standby).'
      else
        while IFS= read -r dev; do
          effective_policy "$dev"
          echo "  $dev: power status UNSUPPORTED; smartctl -n standby cannot be trusted to avoid a spin-up. Effective policy: $eff_policy"
          [[ $eff_policy == never-wake ]] || echo "    Recommendation: set WAKE_POLICY[\"$dev\"]=never-wake (prefer the persistent /dev/disk/by-id path)."
        done <<<"$found"
      fi
    fi
  fi
  exit 0
fi
header=$'timestamp_utc\tdevice\tid\tmodel\thealth\ttemperature_c\tpower_on_hours\treallocated\tpending\tmedia_errors\tgb_written\twear_percent\tlast_test'
storage_header="$header"$'	interface	write_counter	write_raw	bytes_per_unit	wear_counter	wear_raw	erase_counter	erase_raw'
missing_metrics=$'unavailable	unavailable	unavailable	unavailable	unavailable	unavailable	unavailable	unavailable'
# SMART counters can exceed the precision of awk numbers. Operate one decimal
# digit at a time and keep the intermediate counter and byte values as strings.
decimal_math='
  function normalize(value) {
    sub(/^0+/, "", value)
    return value == "" ? "0" : value
  }
  function multiply(value, factor,    i, digit, carry, result) {
    carry=0; result=""
    for (i=length(value); i>0; i--) {
      digit=substr(value,i,1)*factor+carry
      result=(digit%10) result
      carry=int(digit/10)
    }
    if (carry) result=sprintf("%d",carry) result
    return normalize(result)
  }
  function difference(current, previous,    i, j, digit, borrow, result) {
    current=normalize(current); previous=normalize(previous)
    if (length(current)<length(previous) ||
        (length(current)==length(previous) && ("x" current)<("x" previous))) return "unavailable"
    borrow=0; result=""
    j=length(previous)
    for (i=length(current); i>0; i--) {
      digit=substr(current,i,1)-(j>0 ? substr(previous,j,1) : 0)-borrow
      borrow=(digit<0)
      result=(digit+10*borrow) result
      j--
    }
    return normalize(result)
  }
'
clean() {
 local v=$1
 v=${v//$'\t'/ }
 v=${v//$'\n'/ }
 v=${v//$'\r'/ }
 printf '%s' "${v:0:180}"
}
# An existing nonempty history must use the legacy or extended schema. Check
# before SMART access so an incompatible file never causes a disk wake-up.
# A header without a terminating newline is incomplete and unsafe to append.
snapshot_header_safe() {
  [[ -s $db ]] || return 0
  IFS= read -r existing_header < "$db" || return 1
  [[ $existing_header == "$header" || $existing_header == "$storage_header" ]]
}
# Existing rows must match their header, valid UTC timestamps, recognized metric/status values and a final newline.
# Otherwise an append can silently join a truncated last row or mix schemas.
# This is a read-only check, repeated under the append lock.
snapshot_rows_safe() {
  [[ -s $db ]] || return 0
  [[ $(tail -c 1 -- "$db"; printf '.') == $'\n.' ]] || return 1
  awk -F '\t' '
    # Validate UTC calendar timestamps without date(1) or external dependencies.
    # This checks Gregorian day ranges (including leap years), not leap seconds.
    function valid_utc(s, y, mo, d, h, mi, sec, days) {
      if (s !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/) return 0
      y=substr(s,1,4)+0; mo=substr(s,6,2)+0; d=substr(s,9,2)+0
      h=substr(s,12,2)+0; mi=substr(s,15,2)+0; sec=substr(s,18,2)+0
      if (y<1 || mo<1 || mo>12 || h>23 || mi>59 || sec>60) return 0
      days=(mo==2 ? ((y%4==0 && (y%100!=0 || y%400==0)) ? 29 : 28) : ((mo==4 || mo==6 || mo==9 || mo==11) ? 30 : 31))
      return d>=1 && d<=days
    }
    # These are the values the writer emits; reject corrupted numeric/status
    # fields before a live probe, rather than mixing them into the history.
    # NVMe percentage-used can legitimately exceed 100.
    function valid_count(v) {return v == "unavailable" || v ~ /^[0-9]+$/}
    function valid_written(v) {return v == "unavailable" || v ~ /^[0-9]+([.][0-9]+)?$/}
    NR==1 {width=NF}
    NR > 1 && (NF != width || $1 == "" || $2 == "" || $3 == "" || !valid_utc($1)) {exit 1}
    NR > 1 && ($5 !~ /^(passed|failed|unavailable)$/ ||
               $13 !~ /^(unavailable|in_progress|completed_ok|failed_or_interrupted)$/ ||
               !valid_count($6) || !valid_count($7) || !valid_count($8) ||
               !valid_count($9) || !valid_count($10) || !valid_written($11) ||
               !valid_count($12)) {exit 1}
    function raw_count(v) {return v ~ /^[0-9]+$/ && length(v)<=39}
    NR>1 && width==21 {
      if ($14 !~ /^(nvme|sata|ata|scsi|unavailable)$/) exit 1
      if ($15=="unavailable") {if ($16!="unavailable" || $17!="unavailable") exit 1}
      else if (!raw_count($16) ||
        !(($15=="nvme_data_units_written" && $17=="512000") ||
          ($15=="ata_host_writes_32mib" && $17=="33554432") ||
          ($15=="ata_total_lbas_written" && ($17=="unavailable" ||
           ($17 ~ /^[1-9][0-9]*$/ && $17>=512 && $17<=65536))))) exit 1
      if ($18=="unavailable") {if ($19!="unavailable") exit 1}
      else if (!raw_count($19) || $18 !~ /^(nvme_percentage_used|ata_percent_lifetime_remain)$/ ||
               ($18=="ata_percent_lifetime_remain" && $19>100)) exit 1
      if ($20=="unavailable") {if ($21!="unavailable") exit 1}
      else if ($20!="ata_average_block_erase_count" || !raw_count($21)) exit 1
    }
  ' "$db"
}
if ((refresh)); then
  # Reject dot/dot-dot traversal and ambiguous repeated slashes before SMART access.
  [[ $device == /dev/* && $device != *$'\n'* && $device != *$'\t'* &&
     $device != *'//'* && ! $device =~ (^|/)\.\.?(/|$) ]] || {
    echo 'Explicit /dev/... path required' >&2; exit 2;
  }
  # Refuse unsafe cache paths before touching a disk. A symlinked lock file
  # would otherwise be opened with shell redirection as root. This is a
  # best-effort guard; state directories must remain under trusted parents.
  snapshot_lock="$state/health/.snapshots.lock"
  # Walk every directory component, including ancestors of --state-dir.
  # Checking only the final state/health paths misses e.g. /tmp/link/state
  # where link is a symlink. These checks remain best-effort against races.
  snapshot_directory_chain_safe() {
    local rest="$state/health" part prefix
    if [[ $rest == /* ]]; then prefix=/; rest=${rest#/}; else prefix=.; fi
    while [[ -n $rest ]]; do
      part=${rest%%/*}
      if [[ $rest == */* ]]; then rest=${rest#*/}; else rest=''; fi
      [[ -z $part || $part == . ]] && continue
      prefix="${prefix%/}/$part"
      [[ ! -L $prefix && ( ! -e $prefix || -d $prefix ) ]] || return 1
    done
  }
  # A regular file can still be a hard link to an unrelated inode. Refuse
  # multi-linked cache/lock targets before probing or appending as root.
  # GNU stat is needed only for an explicit live refresh.
  snapshot_single_link() {
    local target=$1 links
    [[ ! -L $target ]] || return 1
    [[ ! -e $target ]] && return 0
    [[ -f $target ]] || return 1
    links=$(stat -c %h -- "$target") || return 1
    [[ $links == 1 ]]
  }
  snapshot_targets_safe() {
    snapshot_directory_chain_safe &&
    [[ ! -L $state && ! -L "$state/health" ]] &&
    snapshot_single_link "$db" &&
    snapshot_single_link "$counters_db" &&
    snapshot_single_link "$snapshot_lock"
  }
  snapshot_targets_safe || { echo 'Unsafe SMART snapshot storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
  snapshot_header_safe || { echo 'Incompatible SMART snapshot header; refusing to append' >&2; exit 1; }
  snapshot_rows_safe || { echo 'Malformed SMART snapshot rows; refusing to append' >&2; exit 1; }
  counters_header_safe || { echo 'Incompatible SMART counters file (health/counters.tsv); refusing to append' >&2; exit 1; }
  load_wake_policy || { echo 'Wake policy cannot be evaluated; refusing to read the disk (no smartctl was run)' >&2; exit 1; }
  effective_policy "$device"
  if [[ $eff_policy == never-wake ]] || { ((scheduled)) && [[ $eff_policy != allow-scheduled ]]; }; then
    echo "Refusing SMART read of $device: wake policy is $eff_policy (source: $eff_source); no smartctl was run" >&2
    exit 3
  fi
  command -v smartctl >/dev/null || { echo 'smartctl required only for live refresh' >&2; exit 1; }
  ((scheduled)) || echo "SMART read from $device may wake disk" >&2
  # smartctl uses an eight-bit exit mask, not a simple success/failure code.
  # Bits 0-2 mean invalid arguments, device open/identify failure, or failed
  # SMART command. Do not save a misleading partial snapshot even if a bridge
  # printed a plausible model/health header before reporting an access error.
  # Bits 3-7 indicate disk health findings and can accompany usable reports.
  smart_status=0
  if ((scheduled)); then
    # A scheduled reading never wakes a disk: smartctl stops if it reports standby.
    raw=$(smartctl -n standby -a -- "$device" 2>&1) || smart_status=$?
    if grep -Eq 'Device is in (STANDBY|SLEEP)' <<<"$raw"; then
      echo "Skipped scheduled SMART read of $device: disk in standby, not woken; snapshot not saved" >&2
      exit 4
    fi
  else
    raw=$(smartctl -a -- "$device" 2>&1) || smart_status=$?
  fi
  if ((smart_status & 7)); then
    echo "SMART acquisition failed (smartctl exit mask $smart_status; command/device/SMART access error); snapshot not saved" >&2
    exit 1
  fi
  grep -Eq '^(Model Number|Device Model|SMART overall-health self-assessment test result|SMART Health Status|SMART/Health Information)' <<<"$raw" || { echo 'No readable SMART report; snapshot not saved' >&2; exit 1; }
  model=$(awk -F: '/^(Device Model|Model Number):/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}' <<<"$raw")
  # SCSI/USB bridges may use "Serial number:" rather than "Serial Number:".
  # Preserve a firmware serial as the cached ID instead of the volatile /dev path.
  # Generic placeholder serials (including zero-only, all-F and OEM filler strings)
  # are not unique; use WWN or the explicit device path instead.
  serial=$(awk -F: 'tolower($1) ~ /^[[:space:]]*serial[[:space:]]+number[[:space:]]*$/ {sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2); s=tolower($2); compact=s; gsub(/[-:._\/[:space:]]/, "", compact); if (s=="unknown" || s=="unavailable" || s=="none" || s=="n/a" || s=="not available" || s=="not specified" || s=="to be filled by o.e.m." || compact ~ /^0+$/ || compact ~ /^f+$/) exit; print $2; exit}' <<<"$raw")
  # Some ATA/SCSI reports expose a WWN but no serial. Accept only a full
  # 16-hex-digit identifier excluding all-zero/all-F sentinels; never invent one from a /dev path.
  # Keep serial precedence to preserve existing snapshot IDs.
  wwn=$(awk -F: 'tolower($1) ~ /^[[:space:]]*(lu[[:space:]]+)?wwn[[:space:]]+device[[:space:]]+id[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); if (length($2)==16 && $2 ~ /^[[:xdigit:]]+$/ && $2 !~ /^0+$/ && tolower($2) !~ /^f+$/) {print tolower($2); exit}}' <<<"$raw")
  id=$device
  if [[ -n $serial ]]; then id=$serial
  elif [[ -n $wwn ]]; then id="wwn:$wwn"
  fi
  if [[ $id == "$device" ]]; then
    echo "SMART identity warning: no reliable serial/WWN; device-path ID may change after reboot ($device)" >&2
  fi
  health=unavailable
  if grep -Eq 'SMART overall-health self-assessment test result:[[:space:]]*PASSED|SMART Health Status:[[:space:]]*OK' <<<"$raw"; then health=passed
  elif grep -Eiq 'SMART overall-health self-assessment test result:[[:space:]]*FAILED|SMART Health Status:[[:space:]]*(FAILED|BAD)' <<<"$raw"; then health=failed
  fi
  temp=$(awk -F: '/^Temperature:/ {sub(/^[[:space:]]+/, "", $2); split($2,a," "); if(a[1] ~ /^[0-9]+$/) print a[1]; exit}' <<<"$raw")
  [[ -n $temp ]] || temp=$(awk '$2=="Temperature_Celsius" || $2=="Airflow_Temperature_Cel" {if($10 ~ /^[0-9]+$/) {print $10; exit}}' <<<"$raw")
  hours=$(awk -F: '/^Power On Hours:/ {sub(/^[[:space:]]+/, "", $2); gsub(/,/, "", $2); split($2,a," "); if(a[1] ~ /^[0-9]+$/) print a[1]; exit}' <<<"$raw")
  [[ -n $hours ]] || hours=$(awk '$2=="Power_On_Hours" && $10 ~ /^[0-9]+$/ {print $10; exit}' <<<"$raw")
  realloc=$(awk '$2=="Reallocated_Sector_Ct" && $10 ~ /^[0-9]+$/ {print $10; exit}' <<<"$raw")
  pending=$(awk '$2=="Current_Pending_Sector" && $10 ~ /^[0-9]+$/ {print $10; exit}' <<<"$raw")
  media=$(awk -F: '/^Media and Data Integrity Errors:/ {gsub(/[,[:space:]]/, "", $2); if($2 ~ /^[0-9]+$/) print $2; exit}' <<<"$raw")
  metrics=$(awk '
    function counter(v) {return v ~ /^[0-9]+$/ && length(v)<=39}
    BEGIN {
      OFS="\t"
      interface=write_name=write_raw=factor=wear_name=wear_raw=erase_name=erase_raw="unavailable"
    }
    /^NVMe Version:|^SMART\/Health Information.*NVMe/ {interface="nvme"}
    /^SATA Version is:/ {interface="sata"}
    /^ATA Version is:/ && interface=="unavailable" {interface="ata"}
    /^SMART Health Status:/ && interface=="unavailable" {interface="scsi"}
    /^Data Units Written:/ {
      value=$0
      sub(/^Data Units Written:[[:space:]]*/, "", value)
      split(value, parts, /[[:space:]]+/)
      value=parts[1]
      gsub(/,/, "", value)
      if (counter(value) && (parts[1] ~ /^[0-9]+$/ ||
          parts[1] ~ /^[0-9][0-9]?[0-9]?(,[0-9][0-9][0-9])+$/)) nvme_writes=value
    }
    /^Percentage Used:[[:space:]]*[0-9]+%[[:space:]]*$/ {
      value=$0
      gsub(/[^0-9]/, "", value)
      if (counter(value)) nvme_wear=value
    }
    /^Sector Sizes?:[[:space:]]+[0-9]+ bytes logical/ {
      sector_size=$3
    }
    $1 ~ /^[0-9]+$/ && $3 ~ /^0x[[:xdigit:]]+$/ {
      if (interface=="unavailable") interface="ata"
      if ($2=="Total_LBAs_Written" && counter($10)) ata_lbas=$10
      if ($2=="Host_Writes_32MiB" && counter($10)) ata_mib=$10
      if ($2=="Percent_Lifetime_Remain" && counter($4) && $4<=100) ata_wear=$4
      if ($2 ~ /^(Avg|Average)_Block-Erase_Count$/ && counter($10)) ata_erase=$10
    }
    END {
      if (nvme_writes!="" || nvme_wear!="") interface="nvme"
      if (interface=="nvme") {
        if (nvme_writes!="") {
          write_name="nvme_data_units_written"; write_raw=nvme_writes; factor="512000"
        }
        if (nvme_wear!="") {wear_name="nvme_percentage_used"; wear_raw=nvme_wear}
      } else if (interface=="ata" || interface=="sata") {
        if (ata_mib!="") {
          write_name="ata_host_writes_32mib"; write_raw=ata_mib; factor="33554432"
        } else if (ata_lbas!="") {
          write_name="ata_total_lbas_written"; write_raw=ata_lbas
          if (sector_size>=512 && sector_size<=65536) factor=sprintf("%d",sector_size)
        }
        if (ata_erase!="") {erase_name="ata_average_block_erase_count"; erase_raw=ata_erase}
        if (ata_wear!="") {wear_name="ata_percent_lifetime_remain"; wear_raw=ata_wear}
      }
      print interface,write_name,write_raw,factor,wear_name,wear_raw,erase_name,erase_raw
    }
  ' <<<"$raw")
  IFS=$'\t' read -r interface write_counter write_raw bytes_per_unit \
    wear_counter wear_raw erase_counter erase_raw <<<"$metrics"
  gb=unavailable wear=unavailable
  if [[ $bytes_per_unit != unavailable ]]; then
    gb=$(awk -v value="$write_raw" -v factor="$bytes_per_unit" 'BEGIN {printf "%.2f", value*factor/1000000000}')
  fi
  case $wear_counter in
    nvme_percentage_used) wear=$wear_raw ;;
    ata_percent_lifetime_remain) wear=$((100 - 10#$wear_raw)) ;;
  esac
  last_test=unavailable
  if grep -Eq 'Self-test status:.*in progress|Self-test execution status:.*in progress' <<<"$raw"; then last_test=in_progress
  elif grep -Eq '^#[[:space:]]*1[[:space:]]' <<<"$raw"; then
    last_test=$(awk '/^#[[:space:]]*1[[:space:]]/ {if($0 ~ /Completed without error/) print "completed_ok"; else if ($0 ~ /failure|Failed|Completed:/) print "failed_or_interrupted"; else print "unavailable"; exit}' <<<"$raw")
  fi
  # Extra degradation and usage counters (#106). Raw ATA values are taken only
  # when they are a plain integer (vendors pack some, e.g. Seagate 188).
  extra=$(awk '
    function n(v) { gsub(/,/, "", v); return (v ~ /^[0-9]+$/ && length(v) <= 15) ? v+0 : "" }
    BEGIN { OFS="\t" }
    $1 ~ /^[0-9]+$/ && $3 ~ /^0x[[:xdigit:]]+$/ {
      if ($1==12) pc=n($10); if ($1==187) ru=n($10); if ($1==188) ct=n($10)
      if ($1==198) ou=n($10); if ($1==199) crc=n($10)
    }
    /^Power Cycles:/ { v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); split(v, a, " "); pc=n(a[1]) }
    /^Available Spare:/ { v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/%.*/, "", v); sp=n(v) }
    /^Available Spare Threshold:/ { v=$0; sub(/^[^:]*:[[:space:]]*/, "", v); sub(/%.*/, "", v); st=n(v) }
    /^Critical Warning:[[:space:]]*0x[[:xdigit:]]+/ { v=$0; sub(/^[^:]*:[[:space:]]*0x/, "", v); split(v, a, " "); cw=0
      for (i=1;i<=length(a[1]);i++) cw=cw*16+index("0123456789abcdef", tolower(substr(a[1],i,1)))-1 }
    END { u="unavailable"; print (pc==""?u:pc), (ru==""?u:ru), (ct==""?u:ct), (ou==""?u:ou), (crc==""?u:crc), (sp==""?u:sp), (st==""?u:st), (cw==""?u:cw) }
  ' <<<"$raw")
  IFS=$'\t' read -r x_cycles x_uncorrect x_timeout x_offline x_crc x_spare x_spare_thr x_crit <<<"$extra"
  stamp=$(date -u -d "@${DISK_WATCH_NOW_EPOCH:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ)
  fields=("$stamp" "$device" "$id" "${model:-unavailable}" "$health" "${temp:-unavailable}" "${hours:-unavailable}" "${realloc:-unavailable}" "${pending:-unavailable}" "${media:-unavailable}" "${gb:-unavailable}" "${wear:-unavailable}" "$last_test" "$interface" "$write_counter" "$write_raw" "$bytes_per_unit" "$wear_counter" "$wear_raw" "$erase_counter" "$erase_raw")
  for i in "${!fields[@]}"; do fields[$i]=$(clean "${fields[$i]}"); done
  umask 077
  mkdir -p -- "$state/health"
  snapshot_targets_safe || { echo 'Unsafe SMART snapshot storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
  # Append-only open avoids truncating a pre-existing regular lock file.
  exec 9>>"$snapshot_lock"
  flock -x 9
  snapshot_targets_safe || { echo 'Unsafe SMART snapshot storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
  snapshot_header_safe || { echo 'Incompatible SMART snapshot header; refusing to append' >&2; exit 1; }
  snapshot_rows_safe || { echo 'Malformed SMART snapshot rows; refusing to append' >&2; exit 1; }
  counters_header_safe || { echo 'Incompatible SMART counters file (health/counters.tsv); refusing to append' >&2; exit 1; }
  if ((retain_set)) || [[ -s $db && $existing_header == "$header" ]]; then
    # Migration and retention use the same lock and staged replacement.
    # Retention is explicitly requested, never automatic. Build the complete
    # candidate in a private file, keep the last N rows for each saved ID in
    # append order, then atomically replace the history under the same lock.
    # If generation fails, leave the existing history byte-for-byte intact.
    retention_input='' retention_output=''
    retention_cleanup() {
      [[ -z $retention_input ]] || rm -f -- "$retention_input"
      [[ -z $retention_output ]] || rm -f -- "$retention_output"
    }
    trap retention_cleanup EXIT
    retention_input=$(mktemp "$state/health/.snapshots-retain-input.XXXXXXXX") || {
      echo 'Cannot stage retained SMART history' >&2; exit 1;
    }
    if ((retain_set)); then
      retention_output=$(mktemp "$state/health/.snapshots-retain-output.XXXXXXXX") || {
        echo 'Cannot stage retained SMART history' >&2; exit 1;
      }
    fi
    if [[ -s $db ]]; then
      if [[ $existing_header == "$header" ]]; then
        awk -v header="$storage_header" -v missing="$missing_metrics" '
          NR==1 {print header; next}
          {print $0 "\t" missing}
        ' "$db" > "$retention_input" || { echo 'Cannot migrate legacy SMART history' >&2; exit 1; }
      else
        cat -- "$db" > "$retention_input" || { echo 'Cannot read SMART history for retention' >&2; exit 1; }
      fi
    else
      printf '%s\n' "$storage_header" > "$retention_input" || { echo 'Cannot stage SMART history header' >&2; exit 1; }
    fi
    (IFS=$'\t'; printf '%s\n' "${fields[*]}") >> "$retention_input" || {
      echo 'Cannot stage new SMART snapshot' >&2; exit 1;
    }
    # First pass counts each ID, second pass retains only its newest N rows.
    # No -v ID interpolation: firmware serials may contain backslashes.
    if ((retain_set)) && ! awk -F '\t' -v max="$retain" '
      FNR==NR {if (FNR>1) total[$3]++; next}
      FNR==1 {print; next}
      {seen[$3]++; if (seen[$3] > total[$3]-max) print}
    ' "$retention_input" "$retention_input" > "$retention_output"; then
      echo 'Cannot build retained SMART history; existing history preserved' >&2; exit 1
    fi
    if ((!retain_set)); then
      retention_output=$retention_input
      retention_input=''
    fi
    [[ -s $retention_output ]] || { echo 'Empty retained SMART history; refusing replacement' >&2; exit 1; }
    chmod 600 -- "$retention_output" || { echo 'Cannot protect retained SMART history' >&2; exit 1; }
    snapshot_targets_safe || { echo 'Unsafe SMART snapshot storage path during retention' >&2; exit 1; }
    snapshot_header_safe && snapshot_rows_safe || {
      echo 'SMART history changed during retention; refusing replacement' >&2; exit 1;
    }
    mv -f -- "$retention_output" "$db" || { echo 'Cannot publish retained SMART history' >&2; exit 1; }
    retention_output=''
    [[ -z $retention_input ]] || rm -f -- "$retention_input"
    retention_input=''
    trap - EXIT
  else
    [[ -s $db ]] || printf '%s\n' "$storage_header" > "$db"
    (IFS=$'\t'; printf '%s\n' "${fields[*]}") >> "$db"
    chmod 600 "$db"
  fi
  # Counters row with the same timestamp and ID as the snapshot row.
  counter_fields=("$stamp" "$id" "$device" "$health" "${hours:-unavailable}" "$x_cycles" "${realloc:-unavailable}" "$x_uncorrect" "$x_timeout" "${pending:-unavailable}" "$x_offline" "$x_crc" "${media:-unavailable}" "$x_spare" "$x_spare_thr" "$x_crit" "${wear:-unavailable}" "${gb:-unavailable}")
  for i in "${!counter_fields[@]}"; do counter_fields[$i]=$(clean "${counter_fields[$i]}"); done
  [[ -s $counters_db ]] || printf '%s\n' "$counters_header" > "$counters_db"
  (IFS=$'\t'; printf '%s\n' "${counter_fields[*]}") >> "$counters_db"
  chmod 600 -- "$counters_db"
  if ((retain_set)); then
    # Same explicit retention as the snapshots: newest N rows per ID.
    counters_tmp=$(mktemp "$state/health/.counters-retain.XXXXXXXX")
    if awk -F '\t' -v max="$retain" 'FNR==NR {if (FNR>1) total[$2]++; next} FNR==1 {print; next} {seen[$2]++; if (seen[$2] > total[$2]-max) print}' \
         "$counters_db" "$counters_db" > "$counters_tmp" && [[ -s $counters_tmp ]]; then
      chmod 600 -- "$counters_tmp"; mv -f -- "$counters_tmp" "$counters_db"
    else
      rm -f -- "$counters_tmp"; echo 'Cannot apply retention to health/counters.tsv; left unchanged' >&2
    fi
  fi
  flock -u 9
  echo "Saved SMART snapshot for $id; reported health: $health (not a guarantee of reliability)" >&2
fi
# Everything after the optional explicit refresh is read-only and disk-safe.
# For status, TSV is key/value data rather than the snapshot row schema.
if [[ $action == status ]]; then
  if [[ $format == tsv ]]; then
    printf 'metric\tvalue\n'
    if [[ -s "$state/kernel.cursor" ]]; then printf 'journal_cursor\tavailable\n'
    else printf 'journal_cursor\tunavailable\n'; fi
  else
    echo 'Disk Watch cached status (no device access)'
    if [[ -s "$state/kernel.cursor" ]]; then echo 'Journal cursor: available'
    else echo 'Journal cursor: unavailable'; fi
  fi
  if [[ -s "$db" ]]; then
    stats=$(awk -F '\t' 'NR>1 && NF>=13 {n++; a[$3]=1; last=$1} END {for(k in a) d++; printf "%d\t%d\t%s", n,d,(last==""?"unavailable":last)}' "$db")
  else stats=$'0\t0\tunavailable'; fi
  IFS=$'\t' read -r n d last <<<"$stats"
  # alerts.state holds only the currently active SMART alert conditions and the
  # epoch of their last notification; recovered conditions are removed.
  active=0 last_alert=unavailable
  if [[ -f "$state/alerts.state" && ! -L "$state/alerts.state" ]]; then
    IFS=$'\t' read -r active last_epoch < <(awk -F '\t' '($2=="warn"||$2=="crit") && $3 ~ /^[0-9]+$/ {n++; if ($3>m) m=$3} END {printf "%d\t%s\n", n, m}' "$state/alerts.state")
    if [[ $last_epoch =~ ^[0-9]+$ ]]; then last_alert=$(date -u -d "@$last_epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unavailable); fi
  fi
  if [[ $format == tsv ]]; then
    printf 'snapshots\t%s\ndisks\t%s\nlast_snapshot\t%s\nlast_alert\t%s\nactive_alerts\t%s\n' "$n" "$d" "$last" "$last_alert" "$active"
  else
    printf 'Snapshots: %s\nDisks with snapshots: %s\nLast snapshot: %s\n' "$n" "$d" "$last"
    if ((active)); then
      printf 'Active SMART alert conditions: %s (last notified %s)\n' "$active" "$last_alert"
    else
      echo 'Last alert: unavailable (no active SMART alert conditions)'
    fi
    [[ $n != 0 ]] || echo 'SMART history: unavailable (no saved snapshots)'
  fi
  exit 0
fi
if [[ $format == tsv ]]; then printf '%s\n' "$header"
elif [[ $format == metrics-tsv ]]; then
  printf '%s\t%s\n' "$storage_header" $'write_bytes\twrite_provenance\twear_provenance\terase_provenance\twrite_delta_bytes'
fi
if [[ ! -s $db ]]; then
  [[ $format != text ]] || echo 'SMART history: unavailable (no saved snapshots).'
  exit 0
fi
# Extended output is computed from one history stream so filtering never
# changes which sample supplied a baseline. Serial and model must agree.
if [[ $format == metrics-tsv ]]; then
  snapshot_header_safe && snapshot_rows_safe || {
    echo 'Invalid SMART snapshot history; cannot report extended metrics' >&2; exit 1;
  }
  SMART_FILTER=$device awk -F '\t' -v action="$action" -v since="$since" -v missing="$missing_metrics" "$decimal_math"'
    BEGIN {OFS=FS; wanted=ENVIRON["SMART_FILTER"]}
    NR==1 {next}
    {
      base=$0
      if (NF==13) {
        base=$0 FS missing
        write_kind=($11=="unavailable" ? "unavailable" : "derived")
        wear_kind=($12=="unavailable" ? "unavailable" : "reported")
        bytes=erase_kind=delta="unavailable"
        delete previous[$3]
      } else {
        write_kind=wear_kind=erase_kind=bytes=delta="unavailable"
        if ($17!="unavailable") {
          bytes=multiply($16,$17)
          write_kind="derived"
        }
        if ($15=="unavailable" && $11!="unavailable") write_kind="derived"
        if ($18=="nvme_percentage_used" || ($18=="unavailable" && $12!="unavailable")) wear_kind="reported"
        if ($18=="ata_percent_lifetime_remain") wear_kind="derived"
        if ($20!="unavailable") erase_kind="reported"
        if ($3 !~ /^\/dev\// && $4!="unavailable" && $17!="unavailable") {
          signature=$4 SUBSEP $15 SUBSEP $17
          if ($3 in previous && $1>recorded_at[$3] && signature==source[$3]) {
            increment=difference($16,previous[$3])
            if (increment!="unavailable") delta=multiply(increment,$17)
          }
          previous[$3]=$16; recorded_at[$3]=$1; source[$3]=signature
        } else delete previous[$3]
      }
      row=base OFS bytes OFS write_kind OFS wear_kind OFS erase_kind OFS delta
      if (wanted!="" && $2!=wanted && $3!=wanted) next
      if (action=="disks" || action=="health") latest[$3]=row
      else if (since=="" || substr($1,1,10)>=since) print row
    }
    END {for (id in latest) print latest[id]}
  ' "$db" | { if [[ $action == disks || $action == health ]]; then sort -t $'\t' -k3,3; else cat; fi; }
  exit 0
fi
# Format as compact records rather than a very wide TSV row in terminals.
format_rows() {
  if [[ $format == tsv ]]; then cut -f 1-13
  else awk -F '\t' 'NF>=13 {
    printf "Disk: %s (%s)\nLast seen: %s | SMART: %s | Last test: %s\n", $3,$4,$1,$5,$13;
    printf "Temp: %s C | Hours: %s | Reallocated: %s | Pending: %s\n", $6,$7,$8,$9;
    printf "Media errors: %s | Written: %s GB | Wear: %s %% | Path: %s\n\n", $10,$11,$12,$2;
  }'
  fi
}
# No smartctl/journalctl calls below this line. Column 3 uses a firmware
# serial if available; otherwise the explicit path. Never infer health from
# fields marked unavailable.
case $action in
 disks|health)
   awk -F '\t' -v wanted="$device" 'NR>1 && NF>=13 && (wanted=="" || $2==wanted || $3==wanted) {latest[$3]=$0} END {for(k in latest) print latest[k]}' "$db" | sort -t $'\t' -k3,3 | format_rows
   ;;
 history)
   awk -F '\t' -v x="$device" 'NR>1 && NF>=13 && ($2==x || $3==x) {print}' "$db" | format_rows
   ;;
 report)
   awk -F '\t' -v date="$since" 'NR>1 && NF>=13 && (date=="" || substr($1,1,10)>=date) {print}' "$db" | format_rows
   ;;
esac
