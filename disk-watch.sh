#!/usr/bin/env bash
set -euo pipefail

# Read-only disk reports bypass notifications and the journal. They accept the
# same leading --config/--state-dir options as the monitor, so both read the
# same state directory. The health helper only calls smartctl after explicit
# --refresh --wake-ok.
report_state_dir() { # $1 CLI state dir, $2 CLI config; prints the state dir or nothing
  local config
  if [[ -n $1 ]]; then printf '%s' "$1"; return; fi
  if [[ -n ${DISK_WATCH_STATE_DIR:-} ]]; then printf '%s' "$DISK_WATCH_STATE_DIR"; return; fi
  config=${2:-${DISK_WATCH_CONFIG:-/etc/disk-watch.conf}}
  # Reports must keep working without a readable config (e.g. non-root users).
  [[ -r $config ]] || return 0
  # shellcheck source=/dev/null
  (declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=(); source "$config" >/dev/null 2>&1; printf '%s' "${STATE_DIR:-}") || true
}
pre_config='' pre_state=''
pre_args=("$@")
while ((${#pre_args[@]} >= 2)) && [[ ${pre_args[0]} == --config || ${pre_args[0]} == --state-dir ]]; do
  if [[ ${pre_args[0]} == --config ]]; then pre_config=${pre_args[1]}; else pre_state=${pre_args[1]}; fi
  pre_args=("${pre_args[@]:2}")
done
case "${pre_args[0]:-}" in
  status|disks|health|history|report|policy)
    report_state=$(report_state_dir "$pre_state" "$pre_config")
    if [[ -n $report_state ]]; then export DISK_WATCH_STATE_DIR=$report_state; fi
    exec bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch-health.sh" "${pre_args[@]}" ;;
  quality)
    report_state=$(report_state_dir "$pre_state" "$pre_config")
    if [[ -n $report_state ]]; then export DISK_WATCH_STATE_DIR=$report_state; fi
    quality_args=("${pre_args[@]:1}")
    [[ -z $pre_config ]] || quality_args+=(--config "$pre_config")
    exec bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch-quality.sh" "${quality_args[@]}" ;;
  devices)
    report_state=$(report_state_dir "$pre_state" "$pre_config")
    if [[ -n $report_state ]]; then export DISK_WATCH_STATE_DIR=$report_state; fi
    devices_args=("${pre_args[@]:1}")
    [[ -z $pre_config ]] || devices_args+=(--config "$pre_config")
    exec bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch-devices.sh" "${devices_args[@]}" ;;
  smart-test)
    report_state=$(report_state_dir "$pre_state" "$pre_config")
    if [[ -n $report_state ]]; then export DISK_WATCH_STATE_DIR=$report_state; fi
    selftest_args=("${pre_args[@]:1}")
    [[ -z $pre_config ]] || selftest_args+=(--config "$pre_config")
    exec bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch-selftest.sh" "${selftest_args[@]}" ;;
esac
unset pre_config pre_state pre_args

# Parse portable CLI options before reading configuration or touching state.
usage() {
  cat <<'USAGE'
Usage: disk-watch.sh [--config FILE] [--state-dir DIR] [init|check|scan|test|smart|daily|failed|alerts [--dry-run]]
       disk-watch.sh [--config FILE] [--state-dir DIR] status|disks|health|history|report [options]
                (see docs/health.md)
       disk-watch.sh [--config FILE] quality [--device ID] [--format text|tsv|jsonl]
                (see docs/quality.md)
       disk-watch.sh [--config FILE] devices [--probe --device /dev/X --wake-ok]
                (see docs/devices.md)
       disk-watch.sh [--config FILE] smart-test start --device /dev/X --type short|long --wake-ok [--yes]
                (see docs/selftest.md)

  check     Scan new kernel messages once (alias of scan; suitable for cron).
  init      Seed the journal cursor without replaying older messages.
  scan      Scan new kernel messages (also the default command).
  test      Send a notification test.
  smart     Forward a smartd notification.
  daily     Send the daily "monitor is alive" summary (disk-watch-daily.timer).
  failed    Report that the monitor itself failed (called by systemd OnFailure=).
  alerts    Evaluate saved SMART snapshots against thresholds and notify only on
            new, escalated, repeated (after cooldown) or recovered conditions.
            --dry-run prints the decisions without notifying or saving state.
            Never calls smartctl or journalctl (see docs/alerts.md).

  --config FILE     Use a trusted Bash configuration file (default /etc/disk-watch.conf).
  --state-dir DIR   Keep cursor and lock files in DIR (default /var/lib/disk-watch).
  --help            Show this help without loading configuration.

Environment: DISK_WATCH_CONFIG, DISK_WATCH_STATE_DIR are also supported.
CLI options take precedence over environment and configuration settings.
USAGE
}

cli_config=''
cli_state_dir=''
command_name=''
dry_run=0
while (($# > 0)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --config|--state-dir)
      option=$1
      if (($# < 2)) || [[ -z ${2:-} || ${2:-} == --* ]]; then
        echo "Missing value for $option" >&2; exit 2
      fi
      if [[ $option == --config ]]; then cli_config=$2; else cli_state_dir=$2; fi
      shift 2
      ;;
    --dry-run) dry_run=1; shift ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n $command_name ]]; then
        echo "Unexpected argument: $1" >&2; usage >&2; exit 2
      fi
      command_name=$1
      shift
      ;;
  esac
done
command_name=${command_name:-scan}
[[ $dry_run == 0 || $command_name == alerts ]] || { echo '--dry-run is only valid with alerts' >&2; exit 2; }
case "$command_name" in
  init|scan|check|test|smart|daily|failed|alerts|message) ;;
  *) echo "Unknown command: $command_name" >&2; usage >&2; exit 2 ;;
esac

CONFIG=${cli_config:-${DISK_WATCH_CONFIG:-/etc/disk-watch.conf}}
if [[ ! -r "$CONFIG" ]]; then echo "Missing config: $CONFIG" >&2; exit 1; fi
# Associative arrays the config may set must be declared before sourcing it,
# in every place that sources it, or a "KEY"-indexed assignment fails.
declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=()
# shellcheck source=/dev/null
source "$CONFIG"
HOST_LABEL=${HOST_LABEL:-$(hostname -s)}
TRANSPORT=${TRANSPORT:-mail}
STATE_DIR=${cli_state_dir:-${DISK_WATCH_STATE_DIR:-${STATE_DIR:-/var/lib/disk-watch}}}
PATTERN=${PATTERN:-'I/O error|medium error|uncorrectable|unrecovered|critical medium|Buffer I/O error|failed command|blk_update_request|nvme.*(error|timeout)|ata[0-9].*(error|exception|failed)'}
# Notification-only commands must not require writable persistent state.
# Journal commands keep the existing private cursor/lock behavior.
if [[ $command_name == init || $command_name == scan || $command_name == check || $command_name == failed ]]; then
  # Do not chmod an existing caller-chosen directory (portable mode).
  umask 077
  if [[ ! -d "$STATE_DIR" ]]; then
    mkdir -p -- "$STATE_DIR"
    chmod 700 -- "$STATE_DIR"
  fi
  CURSOR_FILE="$STATE_DIR/kernel.cursor"
fi

notify() {
  local subject=$1 body=$2
  case "$TRANSPORT" in
    mail)
      command -v sendmail >/dev/null || { echo 'sendmail missing' >&2; return 1; }
      printf 'To: root\nSubject: %s\nContent-Type: text/plain; charset=UTF-8\n\n%s\n' "$subject" "$body" | sendmail -i -t
      ;;
    telegram)
      [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]] || { echo 'Telegram credentials missing' >&2; return 1; }
      command -v curl >/dev/null || { echo 'curl missing' >&2; return 1; }
      # A URL argument would expose the bot token via the process command line.
      # Validate before embedding it in curl's stdin configuration.
      [[ $TG_BOT_TOKEN =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || { echo 'Invalid Telegram bot token format' >&2; return 1; }
      printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TG_BOT_TOKEN" |
        curl --silent --show-error --fail --retry 2 --retry-delay 2 --connect-timeout 5 --max-time 20 \
          --config - -X POST \
          --data-urlencode "chat_id=$TG_CHAT_ID" \
          --data-urlencode "text=$subject

$body" >/dev/null
      ;;
    *) echo "Unknown TRANSPORT: $TRANSPORT" >&2; return 1;;
  esac
}

# ---- Threshold/trend alerts over saved SMART snapshots (#26) -------------
# Reads <state>/health/snapshots.tsv only; never probes disks or the journal.
alert_default() {
  case $1 in
    TEMP_WARN) echo 55;; TEMP_CRIT) echo 65;;
    PENDING_WARN) echo 1;; PENDING_CRIT) echo 20;;
    REALLOCATED_GROWTH_WARN) echo 1;; REALLOCATED_GROWTH_CRIT) echo 20;;
    MEDIA_ERRORS_GROWTH_WARN) echo 1;; MEDIA_ERRORS_GROWTH_CRIT) echo 10;;
    WEAR_WARN) echo 80;; WEAR_CRIT) echo 95;;
    *) echo off;;
  esac
}
# threshold ID RULE -> integer or "off"; per-device override, then global, then default.
alert_threshold() {
  local id=$1 rule=$2 v global
  v=${ALERT_DEVICE_THRESHOLDS["$id:$rule"]-}
  if [[ -z $v ]]; then
    global="ALERT_$rule"; v=${!global-}
  fi
  [[ -n $v ]] || v=$(alert_default "$rule")
  [[ $v == off || $v =~ ^[0-9]{1,9}$ ]] || { echo "Invalid alert threshold for $id $rule: use an integer or off" >&2; return 1; }
  printf '%s\n' "$v"
}
alerts_run() {
  local db="$STATE_DIR/health/snapshots.tsv" statefile="$STATE_DIR/alerts.state"
  local now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
  local warn_cd=${ALERT_COOLDOWN_HOURS:-24} crit_cd=${ALERT_CRITICAL_REPEAT_HOURS:-6}
  [[ $warn_cd =~ ^[0-9]{1,5}$ && $crit_cd =~ ^[0-9]{1,5}$ ]] || { echo 'ALERT_COOLDOWN_HOURS and ALERT_CRITICAL_REPEAT_HOURS must be integers' >&2; return 1; }
  [[ $now =~ ^[0-9]+$ ]] || { echo 'Invalid DISK_WATCH_NOW_EPOCH' >&2; return 1; }
  # Growth rules compare with the first reading ever (default) or, with a window,
  # with the newest reading at or before the window start (#106).
  local window=${ALERT_GROWTH_WINDOW_DAYS:-0}
  [[ $window =~ ^[0-9]{1,4}$ ]] || { echo 'ALERT_GROWTH_WINDOW_DAYS must be an integer number of days (0 = whole history)' >&2; return 1; }
  window=$((10#$window))
  if [[ ! -s $db ]]; then echo 'No saved SMART snapshots; no alerts evaluated.'; return 0; fi
  # Hold the lock while reading and rewriting alert state, so overlapping runs
  # cannot both see the old state and send the same event twice.
  if ((!dry_run)); then
    umask 077
    [[ -d $STATE_DIR ]] || { mkdir -p -- "$STATE_DIR"; chmod 700 -- "$STATE_DIR"; }
    exec 8>"$STATE_DIR/alerts.lock"
    flock -n 8 || { echo 'Another alerts run is active' >&2; return 0; }
  fi
  declare -A prev_level=() prev_time=() new_level=() new_time=()
  local key lvl t
  if [[ -f $statefile && ! -L $statefile ]]; then
    while IFS=$'\t' read -r key lvl t; do
      [[ $lvl == warn || $lvl == crit ]] && [[ $t =~ ^[0-9]+$ ]] || continue
      prev_level[$key]=$lvl; prev_time[$key]=$t; new_level[$key]=$lvl; new_time[$key]=$t
    done < "$statefile"
  fi
  local events='' id dev model ts health
  # Fields: id device model timestamp health, then last/first pairs for temp, pending, reallocated, media_errors, wear.
  while IFS=$'\t' read -r -a f; do
    id=${f[0]} dev=${f[1]} model=${f[2]} ts=${f[3]} health=${f[4]}
    local -a rules=(TEMP:5:abs PENDING:7:abs REALLOCATED:9:growth MEDIA_ERRORS:11:growth WEAR:13:abs)
    local spec name idx kind last first warn crit gw gc level d
    # Health FAILED is always critical; no threshold applies.
    local -a checks=("health:$([[ $health == failed ]] && echo crit || { [[ $health == passed ]] && echo ok || echo unknown; }):health FAILED")
    for spec in "${rules[@]}"; do
      IFS=: read -r name idx kind <<<"$spec"
      last=${f[idx]} first=${f[idx+1]}
      level=unknown
      if [[ $last =~ ^[0-9]+$ ]]; then
        level=ok
        if [[ $kind == abs ]]; then
          warn=$(alert_threshold "$id" "${name}_WARN") || return 1; crit=$(alert_threshold "$id" "${name}_CRIT") || return 1
          [[ $warn == off || $last -lt $warn ]] || level=warn
          [[ $crit == off || $last -lt $crit ]] || level=crit
        elif [[ $first =~ ^[0-9]+$ ]]; then
          gw=$(alert_threshold "$id" "${name}_GROWTH_WARN") || return 1; gc=$(alert_threshold "$id" "${name}_GROWTH_CRIT") || return 1
          d=$((last-first)); ((d >= 0)) || d=0
          [[ $gw == off || $d -lt $gw ]] || level=warn
          [[ $gc == off || $d -lt $gc ]] || level=crit
        fi
      fi
      if [[ $kind == growth ]]; then
        if ((window)); then d="$last (baseline $first, ${window}d window)"; else d="$last (baseline $first)"; fi
      else d="$last"; fi
      checks+=("$name:$level:$name=$d")
    done
    for spec in "${checks[@]}"; do
      IFS=: read -r name level d <<<"$spec"
      key="$id:$name"
      [[ $level != unknown ]] || continue   # unknown data never raises or clears alerts
      local pl=${prev_level[$key]-} pt=${prev_time[$key]-0} kindev=''
      if [[ $level == ok ]]; then
        [[ -z $pl ]] || { kindev=RECOVERED; new_level[$key]=''; }
      elif [[ -z $pl ]]; then kindev=NEW
      elif [[ $pl == warn && $level == crit ]]; then kindev=ESCALATED
      elif [[ $pl == crit && $level == warn ]]; then kindev=IMPROVED
      else
        local cd=$warn_cd; [[ $level == crit ]] && cd=$crit_cd
        ((now - pt >= cd * 3600)) && kindev=REPEAT || kindev=''
      fi
      [[ -n $kindev ]] || continue
      [[ $kindev == RECOVERED ]] || { new_level[$key]=$level; new_time[$key]=$now; }
      events+="[$kindev] ${level^^} $dev ($id, ${model}): $d - snapshot $ts"$'\n'
    done
  done < <(awk -F '\t' -v now="$now" -v window="$window" '
    function num(v) { return v ~ /^[0-9]+$/ ? v : "unavailable" }
    function epoch(ts,   y,m,d,era,yoe,doy,doe) {
      y=substr(ts,1,4)+0; m=substr(ts,6,2)+0; d=substr(ts,9,2)+0
      if (m<=2) y--
      era=int(y/400); yoe=y-era*400; doy=int((153*(m+(m>2?-3:9))+2)/5)+d-1
      doe=yoe*365+int(yoe/4)-int(yoe/100)+doy
      return (era*146097+doe-719468)*86400+substr(ts,12,2)*3600+substr(ts,15,2)*60+substr(ts,18,2)
    }
    NR>1 && NF>=13 {
      id=$3; seen[id]=1; dev[id]=$2; model[id]=$4; ts[id]=$1; health[id]=$5
      split("6 9 8 10 12", col, " ")
      before=(window>0 && epoch($1) <= now-window*86400)
      for (i=1;i<=5;i++) {
        v=num($(col[i])); last[id,i]=v
        if (v=="unavailable") continue
        if (window==0) { if (!((id,i) in first)) first[id,i]=v }
        else if (before || !((id,i) in first)) first[id,i]=v   # rows are in time order
      }
    }
    END { for (id in seen) {
      printf "%s\t%s\t%s\t%s\t%s", id, dev[id], model[id], ts[id], health[id]
      for (i=1;i<=5;i++) printf "\t%s\t%s", last[id,i], ((id,i) in first ? first[id,i] : "unavailable")
      printf "\n" } }' "$db" | sort)
  if [[ -z $events ]]; then echo 'No new alert events.'; return 0; fi
  if ((dry_run)); then printf 'Dry run, nothing sent or saved:\n%s' "$events"; return 0; fi
  notify "DISK ALERT - $HOST_LABEL" "Disk Watch alert events on $HOST_LABEL (from saved SMART snapshots, not a live scan):

$events" || { echo 'Notification failed; alert state not updated, will retry' >&2; return 1; }
  : > "$statefile.tmp"; chmod 600 "$statefile.tmp"
  for key in "${!new_level[@]}"; do [[ -n ${new_level[$key]} ]] || continue; printf '%s\t%s\t%s\n' "$key" "${new_level[$key]}" "${new_time[$key]}" >> "$statefile.tmp"; done
  mv -f "$statefile.tmp" "$statefile"
  printf '%s' "$events"
}

# ---- Disconnect / reconnect / reset classification (#29) -----------------
# Pure text classification of already-read kernel lines; no device probing.
# Nodes are controller-level (ata3, usb 2-1, nvme0). A disk ID is attached only
# when recorded evidence exists, and only with confidence "low" because /dev
# names are not stable; anything else is reported as "unknown".
topology_scan() { # $1 journal text; prints: node<TAB>ndisc<TAB>nreset<TAB>nrecon<TAB>last<TAB>sdname
  awk '
    { m=$0; sub(/^.* kernel: /, "", m) }
    m ~ /^scsi host[0-9]+: usb-storage / { h=m; sub(/^scsi host/, "", h); sub(/:.*/, "", h); p=m; sub(/^scsi host[0-9]+: usb-storage /, "", p); sub(/:.*/, "", p); hostusb[h]=p; next }
    m ~ /^sd [0-9]+:[0-9]+:[0-9]+:[0-9]+: \[sd[a-z]+\] / { h=m; sub(/^sd /, "", h); sub(/:.*/, "", h); d=m; sub(/^[^\[]*\[/, "", d); sub(/\].*/, "", d); sdhost[d]=h; next }
    m ~ /^usb [0-9]+(-[0-9.]+)+: USB disconnect/ { n=m; sub(/^usb /, "", n); sub(/:.*/, "", n); n="usb:" n; disc[n]++; last[n]="disc"; seen[n]=1; next }
    m ~ /^usb [0-9]+(-[0-9.]+)+: reset .*USB device number/ { n=m; sub(/^usb /, "", n); sub(/:.*/, "", n); n="usb:" n; rst[n]++; seen[n]=1; next }
    m ~ /^usb [0-9]+(-[0-9.]+)+: new .*USB device number/ { n=m; sub(/^usb /, "", n); sub(/:.*/, "", n); n="usb:" n; rec[n]++; last[n]="recon"; seen[n]=1; next }
    m ~ /^ata[0-9]+(\.[0-9]+)?: SATA link down/ { n=m; sub(/^ata/, "", n); sub(/[.:].*/, "", n); n="ata:" n; disc[n]++; last[n]="disc"; seen[n]=1; next }
    m ~ /^ata[0-9]+(\.[0-9]+)?: (hard resetting link|soft resetting link|COMRESET failed)/ { n=m; sub(/^ata/, "", n); sub(/[.:].*/, "", n); n="ata:" n; rst[n]++; seen[n]=1; next }
    m ~ /^ata[0-9]+(\.[0-9]+)?: SATA link up/ { n=m; sub(/^ata/, "", n); sub(/[.:].*/, "", n); n="ata:" n; rec[n]++; last[n]="recon"; seen[n]=1; next }
    m ~ /^nvme nvme[0-9]+: (controller is down|Removing after probe failure|device disconnected)/ { n=m; sub(/^nvme /, "", n); sub(/:.*/, "", n); n="nvme:" n; disc[n]++; last[n]="disc"; seen[n]=1; next }
    m ~ /^nvme nvme[0-9]+: (resetting controller|controller reset|I\/O [0-9]+ .*timeout)/ { n=m; sub(/^nvme /, "", n); sub(/:.*/, "", n); n="nvme:" n; rst[n]++; seen[n]=1; next }
    m ~ /^nvme nvme[0-9]+: pci function / { n=m; sub(/^nvme /, "", n); sub(/:.*/, "", n); n="nvme:" n; rec[n]++; last[n]="recon"; seen[n]=1; next }
    END {
      for (d in sdhost) for (n in seen) if (n ~ /^usb:/ && hostusb[sdhost[d]]==substr(n,5)) { if (n in sd) sd[n]="ambiguous"; else sd[n]=d }
      for (n in seen) printf "%s\t%d\t%d\t%d\t%s\t%s\n", n, disc[n], rst[n], rec[n], (n in last ? last[n] : "none"), (n in sd ? sd[n] : (n ~ /^nvme:/ ? substr(n,6) : "none"))
    }' <<<"$1" | sort
}
# Resolve a /dev name to a saved snapshot ID only when exactly one ID ever used it.
topology_disk_label() { # $1 sd/nvme name or none
  local db="$STATE_DIR/health/snapshots.tsv" ids
  if [[ $1 == none || $1 == ambiguous || ! -s $db ]]; then echo 'unknown'; return; fi
  ids=$(awk -F '\t' -v dev="/dev/$1" 'NR>1 && NF>=13 && $2==dev {print $3}' "$db" | sort -u)
  case $(printf '%s' "$ids" | grep -c .) in
    1) echo "$ids (confidence: low, /dev/$1 matched saved snapshot; device names can change)";;
    0) echo "unknown (/dev/$1 has no saved snapshot)";;
    *) echo "unknown (/dev/$1 matches several saved IDs)";;
  esac
}
# Sets topo_events (notifiable text) and topo_state (new state file content).
topology_events() {
  local statefile="$STATE_DIR/topology.state" now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
  local cd_min=${TOPOLOGY_RESET_COOLDOWN_MINUTES:-30}
  [[ $cd_min =~ ^[0-9]{1,5}$ ]] || cd_min=30
  declare -A st=() rt=()
  local node state t
  if [[ -f $statefile && ! -L $statefile ]]; then
    while IFS=$'\t' read -r node state t; do
      [[ $state == down || $state == up ]] && [[ $t =~ ^[0-9]+$ ]] || continue
      st[$node]=$state; rt[$node]=$t
    done < "$statefile"
  fi
  topo_events=''
  local nd nr nc last sd label
  while IFS=$'\t' read -r node nd nr nc last sd; do
    [[ -n $node ]] || continue
    label=$(topology_disk_label "$sd")
    if ((nd > 0)); then
      if [[ ${st[$node]-up} == down && $last == disc ]]; then :   # already known down
      else
        topo_events+="[DISCONNECT] $node x$nd - disk: $label"$'\n'
      fi
      if [[ $last == recon ]]; then
        topo_events+="[RECONNECT] $node - disk: $label (after disconnect in the same scan)"$'\n'; st[$node]=up
      else st[$node]=down; fi
    elif ((nc > 0)) && [[ ${st[$node]-up} == down ]]; then
      topo_events+="[RECONNECT] $node - disk: $label"$'\n'; st[$node]=up
    fi
    if ((nr > 0)) && [[ ${st[$node]-up} != down ]]; then
      if ((now - ${rt[$node]-0} >= cd_min * 60)); then
        topo_events+="[RESET] $node x$nr - disk: $label"$'\n'; rt[$node]=$now
      fi
    fi
    [[ -n ${st[$node]-} ]] || st[$node]=up
    [[ -n ${rt[$node]-} ]] || rt[$node]=0
  done < <(topology_scan "$data")
  topo_state=''
  for node in "${!st[@]}"; do
    [[ ${st[$node]} == down || $((now - ${rt[$node]})) -lt $((cd_min * 60)) ]] || continue
    topo_state+="$node"$'\t'"${st[$node]}"$'\t'"${rt[$node]}"$'\n'
  done
}

# ---- Monitor self-health -------------------------------------------------
# monitor.failed: "<first failure epoch> <last notification epoch>" while the
# scan is failing; removed (with a recovery message) by the next good scan.
fmt_epoch() { if [[ $1 =~ ^[0-9]+$ ]]; then date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; else echo unavailable; fi; }
monitor_failed() {
  local marker="$STATE_DIR/monitor.failed" now first="" last="" repeat logs
  now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
  repeat=${MONITOR_FAILURE_REPEAT_HOURS:-6}
  [[ $repeat =~ ^[0-9]{1,5}$ ]] || repeat=6
  if [[ -f $marker && ! -L $marker ]]; then read -r first last < "$marker" || true; fi
  [[ $first =~ ^[0-9]+$ ]] || first=$now
  [[ $last =~ ^[0-9]+$ ]] || last=0
  if ((last > 0 && now - last < repeat * 3600)); then
    echo 'Monitor failure already notified; within repeat interval'
    return 0
  fi
  logs=$(journalctl -u disk-watch.service -n 10 --no-pager -o cat 2>/dev/null | cut -c1-200 || true)
  notify "DISK WATCH FAILING - $HOST_LABEL" "Disk Watch on $HOST_LABEL cannot check the kernel journal: disk errors are NOT being monitored.
Failing since: $(fmt_epoch "$first")

Last service messages:
${logs:-unavailable}

Inspect: systemctl status disk-watch.service; journalctl -u disk-watch.service -n 30" || return 1
  printf '%s %s\n' "$first" "$now" > "$marker.tmp"
  chmod 600 "$marker.tmp"
  mv -f "$marker.tmp" "$marker"
}
# Called after a successful scan: record it and announce recovery once.
monitor_scan_ok() {
  local marker="$STATE_DIR/monitor.failed" now first last
  now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
  printf '%s\n' "$now" > "$STATE_DIR/last-scan-ok.tmp" && mv -f "$STATE_DIR/last-scan-ok.tmp" "$STATE_DIR/last-scan-ok" || true
  [[ -f $marker && ! -L $marker ]] || return 0
  read -r first last < "$marker" || true
  # Best-effort: a failed recovery message is retried by the next scan.
  if notify "DISK WATCH RECOVERED - $HOST_LABEL" "Disk Watch on $HOST_LABEL is checking the kernel journal again (failing since $(fmt_epoch "${first:-}"))."; then
    rm -f -- "$marker"
  fi
}
daily_report() {
  [[ ${DAILY_REPORT:-on} != off ]] || { echo 'Daily report disabled (DAILY_REPORT=off)'; return 0; }
  local now last_ok status active=0 readings disks=0 last_reading=unavailable db
  now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
  last_ok=unavailable status=OK
  if [[ -s $STATE_DIR/last-scan-ok ]]; then last_ok=$(<"$STATE_DIR/last-scan-ok"); fi
  if [[ -f $STATE_DIR/monitor.failed ]]; then status="FAILING since $(fmt_epoch "$(cut -d' ' -f1 "$STATE_DIR/monitor.failed")")"
  elif [[ ! $last_ok =~ ^[0-9]+$ ]]; then status='NO SUCCESSFUL SCAN RECORDED'
  elif ((now - last_ok > 900)); then status="STALE: no successful scan for $(( (now - last_ok) / 60 )) minutes"
  fi
  if [[ -f $STATE_DIR/alerts.state ]]; then active=$(awk -F '\t' '$2=="warn"||$2=="crit"' "$STATE_DIR/alerts.state" | wc -l); fi
  db="$STATE_DIR/health/snapshots.tsv"
  if [[ -s $db ]]; then
    readings=$(awk -F '\t' 'NR>1 && NF>=13 {a[$3]=1; t=$1} END {n=0; for (k in a) n++; printf "%d %s", n, (t==""?"unavailable":t)}' "$db")
    disks=${readings%% *} last_reading=${readings#* }
  fi
  notify "Disk Watch daily - $HOST_LABEL - $status" "Disk Watch daily report for $HOST_LABEL
Monitor: $status
Last successful kernel scan: $(fmt_epoch "$last_ok")
Active SMART alert conditions: $active
Disks with saved SMART readings: $disks (last reading: $last_reading)

No message tomorrow means this host or its monitor is down."
}

require_journal() {
  command -v journalctl >/dev/null 2>&1 || {
    echo 'journalctl is missing; kernel monitoring needs an accessible systemd journal.' >&2
    return 1
  }
}

case "$command_name" in
  test)
    notify "TEST DISK WATCH - $HOST_LABEL" "Disk Watch notification test from $HOST_LABEL."
    echo 'Notification submitted; verify receipt.'
    ;;
  message)
    # Internal: first stdin line is the subject, the rest the body (used by smart-test check).
    IFS= read -r subject || true
    body=$(cat)
    [[ -n $subject ]] || { echo 'message: empty subject' >&2; exit 2; }
    notify "$subject" "$body"
    ;;
  smart)
    subject="SMART ALERT - $HOST_LABEL - ${SMARTD_DEVICE:-unknown}"
    body="${SMARTD_MESSAGE:-${SMARTD_FAILTYPE:-SMART warning}}"
    notify "$subject" "$body"
    ;;
  init)
    if [[ -s "$CURSOR_FILE" ]]; then echo 'Cursor already exists; no reset.'; exit 0; fi
    require_journal
    latest=$(journalctl -k -n 1 --show-cursor --no-pager -o short-iso) || {
      echo 'Cannot read kernel journal; check journald availability and journal permissions.' >&2
      exit 1
    }
    cursor=$(printf '%s\n' "$latest" | sed -n 's/^-- cursor: //p' | tail -n 1)
    [[ -n "$cursor" ]] || { echo 'Cannot initialize journal cursor' >&2; exit 1; }
    printf '%s\n' "$cursor" > "$CURSOR_FILE"
    chmod 600 "$CURSOR_FILE"
    echo 'Initialized; historic kernel events excluded.'
    ;;
  scan|check)
    [[ -s "$CURSOR_FILE" ]] || { echo 'Run init first' >&2; exit 1; }
    require_journal
    exec 9>"$STATE_DIR/scan.lock"
    flock -n 9 || exit 0
    previous=$(<"$CURSOR_FILE")
    data=$(journalctl -k --after-cursor="$previous" --show-cursor --no-pager -o short-iso) || {
      echo 'Cannot read kernel journal; check journald availability, permissions or cursor validity.' >&2
      exit 1
    }
    cursor=$(printf '%s\n' "$data" | sed -n 's/^-- cursor: //p' | tail -n 1)
    [[ -n "$cursor" ]] || { monitor_scan_ok; exit 0; }
    matches=$(printf '%s\n' "$data" | grep -Ei "$PATTERN" || true)
    topology_events
    extra=''
    [[ -z $topo_events ]] || extra="

Disconnect/reset events (best-effort, from the kernel journal; disk shown only when recorded evidence exists):
$topo_events"
    if [[ -n "$matches" ]]; then
      count=$(printf '%s\n' "$matches" | wc -l)
      sample=$(printf '%s\n' "$matches" | tail -n 8 | cut -c1-220)
      notify "DISK I/O ALERT - $HOST_LABEL ($count events)" "New kernel disk/storage errors on $HOST_LABEL:

$sample$extra

Inspect: journalctl -k"
      # Logging is best-effort; an already-delivered alert must not be retried.
      logger -t disk-watch "Sent alert for $count kernel events" || true
    elif [[ -n $topo_events ]]; then
      notify "DISK EVENT - $HOST_LABEL" "Disk topology events on $HOST_LABEL:$extra

Inspect: journalctl -k"
      logger -t disk-watch "Sent disk topology event alert" || true
    fi
    # State follows delivery; the cursor only advances after both succeed.
    printf '%s' "$topo_state" > "$STATE_DIR/topology.state.tmp"
    chmod 600 "$STATE_DIR/topology.state.tmp"
    mv -f "$STATE_DIR/topology.state.tmp" "$STATE_DIR/topology.state"
    printf '%s\n' "$cursor" > "$CURSOR_FILE.tmp"
    chmod 600 "$CURSOR_FILE.tmp"
    mv -f "$CURSOR_FILE.tmp" "$CURSOR_FILE"
    monitor_scan_ok
    ;;
  alerts)
    alerts_run
    ;;
  daily)
    daily_report
    ;;
  failed)
    monitor_failed
    ;;
  *) echo "Unsupported command: $command_name" >&2; exit 2;;
esac
