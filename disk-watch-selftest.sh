#!/usr/bin/env bash
# Disk Watch SMART self-tests (#19 start, #25 status/check). Only the
# non-destructive firmware self-tests "short" and "long" are ever requested.
set -euo pipefail
export LC_ALL=C
help() {
cat <<'HELP'
Usage: disk-watch.sh smart-test start --device /dev/PATH --type short|long --wake-ok [--yes]
       disk-watch.sh smart-test status [--device ID|PATH]
       disk-watch.sh smart-test check [--device ID|PATH]
       disk-watch.sh smart-test run-scheduled
       disk-watch.sh smart-test history [--device ID|PATH] [--format tsv|csv|jsonl]
       disk-watch.sh smart-test prune --retain-per-disk N
  start    Check the disk, show what would run, and start the self-test with --yes
  status   Saved state of the last self-test per disk; never contacts a disk
  check    Read the drive's self-test log for tests still pending and record the
           outcome. Skips disks in standby (never wakes one) and never-wake disks.
           Notifies per SELFTEST_NOTIFY (problems|all|off, default problems).
  run-scheduled  For disk-watch-selftest.timer: runs check, then starts the tests
           due in SELFTEST_SCHEDULE (empty by default: nothing is started) inside
           SELFTEST_HOURS, only on disks with wake policy allow-scheduled.
Options:
  --device PATH      Explicit /dev path for start; prefer /dev/disk/by-id/...
  --type short|long  Firmware self-test kind. Both are read-only for user data.
  history  Export the self-test log (read-only; csv cells are formula-neutralised)
  prune    Keep the newest N log rows per disk; rows of a still-open test are always kept
  --wake-ok          Required for start: checking and testing may spin up a sleeping disk
  --scheduled        Instead of --wake-ok/--yes, for schedulers: only allow-scheduled disks;
                     a missing device is skipped
  --yes              Start the test; without it only the preview is shown
  --config FILE      Config providing WAKE_POLICY, SELFTEST_NOTIFY (default /etc/disk-watch.conf)
  --state-dir DIR    Override state storage (self-test log in DIR/selftest/log.tsv)
Never runs write tests, offline scans, selective tests or anything that changes data.
A disk with wake policy never-wake is refused before smartctl runs.
States: pending, running, completed, failed, aborted, unavailable.
HELP
}
(($#)) || { help >&2; exit 2; }
action=$1; shift
case $action in start|status|check|run-scheduled|history|prune) ;; --help|-h) help; exit 0;; *) help >&2; exit 2;; esac
state=${DISK_WATCH_STATE_DIR:-/var/lib/disk-watch}
device='' type='' wake=0 yes=0 scheduled=0 config_file='' format=tsv format_set=0 retain=''
while (($#)); do
  case $1 in
    --help|-h) help; exit 0 ;;
    --device|--type|--config|--state-dir|--format|--retain-per-disk)
      (($# >= 2)) && [[ -n $2 ]] || { echo "Missing value: $1" >&2; exit 2; }
      case $1 in --device) device=$2;; --type) type=$2;; --config) config_file=$2;; --state-dir) state=$2;;
        --format) format=$2; format_set=1;; --retain-per-disk) retain=$2;; esac
      shift 2 ;;
    --wake-ok) wake=1; shift ;;
    --yes) yes=1; shift ;;
    --scheduled) scheduled=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
if [[ $action == start ]]; then
  # Allowlist: these are the only values ever passed to smartctl -t.
  case $type in short|long) ;; *) echo 'Use --type short|long' >&2; exit 2;; esac
  ((!(scheduled && (wake || yes)))) || { echo '--scheduled replaces --wake-ok and --yes' >&2; exit 2; }
  ((!scheduled)) || yes=1
else
  [[ -z $type && $wake == 0 && $yes == 0 && $scheduled == 0 ]] || { echo "smart-test $action accepts only --device, --config and --state-dir" >&2; exit 2; }
  [[ $action != run-scheduled || -z $device ]] || { echo 'run-scheduled takes disks from SELFTEST_SCHEDULE, not --device' >&2; exit 2; }
fi
[[ $format_set == 0 || $action == history ]] || { echo '--format is only valid with history' >&2; exit 2; }
[[ $format =~ ^(tsv|csv|jsonl)$ ]] || { echo 'Use --format tsv|csv|jsonl' >&2; exit 2; }
if [[ $action == prune ]]; then
  [[ $retain =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'Use prune --retain-per-disk N with an integer from 1 to 999999' >&2; exit 2; }
  [[ -z $device ]] || { echo 'prune applies to every disk; --device is not accepted' >&2; exit 2; }
else
  [[ -z $retain ]] || { echo '--retain-per-disk is only valid with prune' >&2; exit 2; }
fi
valid_dev_path() {
  [[ $1 == /dev/* && $1 != *$'\n'* && $1 != *$'\t'* && $1 != *'//'* && ! $1 =~ (^|/)\.\.?(/|$) ]]
}
if [[ $action == start ]]; then
  valid_dev_path "$device" || { echo 'Explicit /dev/... path required' >&2; exit 2; }
  ((wake || scheduled)) || { echo "Self-test of $device needs --wake-ok: checking and testing may spin up a sleeping disk" >&2; exit 2; }
fi

dir="$state/selftest" log="$state/selftest/log.tsv" lock="$state/selftest/.lock"
log_header=$'timestamp_utc\tdevice\tid\tmodel\ttype\tevent\tdetail'
single_regular() { [[ ! -L $1 ]] && { [[ ! -e $1 ]] || { [[ -f $1 ]] && [[ $(stat -c %h -- "$1") == 1 ]]; }; }; }
targets_safe() { [[ ! -L $state && ! -L $dir ]] && { [[ ! -e $dir ]] || [[ -d $dir ]]; } && single_regular "$log" && single_regular "$lock"; }
log_compatible() {
  [[ -s $log ]] || return 0
  local first; IFS= read -r first < "$log" || true
  [[ $first == "$log_header" ]]
}

# Latest row per disk ID: id, device, model, type, start time, state, detail, time.
# "started" becomes pending; unavailable keeps the test open for a later check.
summary() {
  [[ -s $log ]] || return 0
  awk -F '\t' 'NR>1 && NF==7 {
      if ($6=="started") { order[$3]=++n; dev[$3]=$2; model[$3]=$4; type[$3]=$5; start[$3]=$1; st[$3]="pending"; det[$3]=$7; at[$3]=$1 }
      else if ($6=="start_failed" && ($3 in st) && st[$3] ~ /^(pending|running|unavailable)$/) next
      else if ($6=="start_failed") { order[$3]=++n; dev[$3]=$2; model[$3]=$4; type[$3]=$5; start[$3]=$1; st[$3]="start_failed"; det[$3]=$7; at[$3]=$1 }
      else if ($3 in st) { st[$3]=$6; if ($6!="running" || $7!="") det[$3]=$7; at[$3]=$1 }
    }
    END { for (id in order) printf "%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", order[id], id, dev[id], model[id], type[id], start[id], st[id], det[id], at[id] }' "$log" |
    sort -n | cut -f 2-
}
open_state() { [[ $1 == pending || $1 == running || $1 == unavailable ]]; }

if [[ $action == history ]]; then
  log_compatible || { echo 'Incompatible self-test log header' >&2; exit 1; }
  [[ -s $log ]] || { printf '%s\n' "$log_header" | { [[ $format == jsonl ]] && cat >/dev/null || tr '\t' "$([[ $format == csv ]] && echo , || printf '\t')"; }; exit 0; }
  SELFTEST_FILTER=$device awk -F '\t' -v fmt="$format" '
    function esc(v,   o,i,c) { o=""; for (i=1;i<=length(v);i++) { c=substr(v,i,1)
        if (c=="\\") o=o "\\\\"; else if (c=="\"") o=o "\\\""; else if (c ~ /[[:cntrl:]]/) o=o " "; else o=o c }; return o }
    function cell(v) { if (v ~ /^[=+@-]/) v="\047" v; if (v ~ /[",\r\n]/ || v ~ /^ | $/) { gsub(/"/, "\"\"", v); v="\"" v "\"" }; return v }
    BEGIN { want=ENVIRON["SELFTEST_FILTER"] }
    NR==1 { for (i=1;i<=NF;i++) h[i]=$i; n=NF
            if (fmt=="tsv") print; else if (fmt=="csv") { l=""; for (i=1;i<=n;i++) l=l (i>1?",":"") h[i]; print l }; next }
    NF!=n { next }
    want!="" && $2!=want && $3!=want { next }
    fmt=="tsv" { print; next }
    fmt=="csv" { l=""; for (i=1;i<=n;i++) l=l (i>1?",":"") cell($i); print l; next }
    { l="{"; for (i=1;i<=n;i++) l=l (i>1?",":"") "\"" h[i] "\":\"" esc($i) "\""; print l "}" }
  ' "$log"
  exit 0
fi
if [[ $action == prune ]]; then
  targets_safe || { echo 'Unsafe self-test storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
  log_compatible || { echo 'Incompatible self-test log header; nothing pruned' >&2; exit 1; }
  [[ -s $log ]] || { echo 'No self-test log; nothing to prune.'; exit 0; }
  umask 077
  exec 9>>"$lock"
  flock -n 9 || { echo 'Another self-test command is running; try again later' >&2; exit 1; }
  tmp=$(mktemp "$dir/.log-prune.XXXXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  # Keep the newest N rows per disk ID, plus every row from its last start on,
  # so an open test never loses the row that identifies it.
  awk -F '\t' -v max="$retain" '
    FNR==NR { if (FNR>1) { total[$3]++; if ($6=="started" || $6=="start_failed") last[$3]=total[$3] }; next }
    FNR==1 { print; next }
    { seen[$3]++; if (seen[$3] > total[$3]-max || seen[$3] >= last[$3]) print }
  ' "$log" "$log" > "$tmp" || { echo 'Cannot build pruned log; nothing changed' >&2; exit 1; }
  before=$(($(wc -l < "$log") - 1)) after=$(($(wc -l < "$tmp") - 1))
  chmod 600 -- "$tmp"
  targets_safe || { echo 'Unsafe self-test storage path; nothing changed' >&2; exit 1; }
  mv -f -- "$tmp" "$log"
  trap - EXIT
  echo "Pruned self-test log: $before rows -> $after rows (newest $retain per disk, open tests kept)"
  exit 0
fi
if [[ $action == status ]]; then
  log_compatible || { echo 'Incompatible self-test log header' >&2; exit 1; }
  rows=$(summary)
  [[ -z $device ]] || rows=$(awk -F '\t' -v d="$device" '$1==d || $2==d' <<<"$rows")
  if [[ -z $rows ]]; then echo 'No self-tests recorded.'; exit 0; fi
  while IFS=$'\t' read -r id dev model ttype started st det at; do
    echo "Disk:    $id ($model) at $dev"
    echo "Test:    $ttype, started $started"
    echo "State:   $st (as of $at)${det:+ - $det}"
    if [[ $st == pending || $st == running ]]; then echo '         Run "disk-watch.sh smart-test check" to read the result from the drive.'; fi
    echo
  done <<<"$rows"
  exit 0
fi

# ---- run-scheduled: a dispatcher. Each step is a separate command that takes the lock itself.
if [[ $action == run-scheduled ]]; then
  cfg=${config_file:-${DISK_WATCH_CONFIG:-/etc/disk-watch.conf}}
  self=("$(dirname "${BASH_SOURCE[0]}")/disk-watch-selftest.sh")
  common=(--state-dir "$state"); [[ -z $config_file ]] || common+=(--config "$config_file")
  bash "${self[@]}" check "${common[@]}" || echo 'Self-test check failed; continuing with the schedule' >&2
  [[ -r $cfg ]] || { echo "No readable config ($cfg); no scheduled readings or self-tests"; exit 0; }
  now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
  epoch_of() { [[ -n $1 ]] && date -u -d "$1" +%s 2>/dev/null || echo 0; }
  volatile_name() { [[ $1 =~ ^/dev/(sd[a-z]+|hd[a-z]+|vd[a-z]+|nvme[0-9]+n[0-9]+)$ ]]; }
  # ---- Scheduled SMART readings (#113): any hour, allow-scheduled disks only, never waking one.
  readings=$(bash -c 'declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=(); source "$1" >/dev/null 2>&1 </dev/null || exit 1
                      for k in "${!SMART_READINGS[@]}"; do printf "%s\t%s\n" "$k" "${SMART_READINGS[$k]}"; done' _ "$cfg") || {
    echo "Cannot evaluate SMART_READINGS from $cfg; no scheduled readings" >&2; readings=''; }
  snapshots="$state/health/snapshots.tsv" took=0
  while IFS=$'\t' read -r key every; do
    [[ -n $key ]] || continue
    if ! valid_dev_path "$key" || volatile_name "$key"; then
      echo "SMART_READINGS key must be a persistent /dev/disk/by-id path: $key" >&2; continue; fi
    [[ $every =~ ^[1-9][0-9]{0,3}$ ]] || { echo "Invalid SMART_READINGS interval for $key: hours from 1 to 9999" >&2; continue; }
    last=''
    [[ ! -s $snapshots ]] || last=$(awk -F '\t' -v d="$key" 'NR>1 && $2==d {l=$1} END {print l}' "$snapshots")
    # Five minutes of slack absorbs the timer's randomized delay.
    if ((now - $(epoch_of "$last") < every * 3600 - 300)); then echo "$key: SMART reading not due"; continue; fi
    [[ -e $key ]] || { echo "$key: not present; no SMART reading"; continue; }
    rargs=(health --device "$key" --refresh --scheduled --state-dir "$state"); [[ -z $config_file ]] || rargs+=(--config "$config_file")
    rc=0; rerr=$(bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch-health.sh" "${rargs[@]}" 2>&1 >/dev/null) || rc=$?
    case $rc in
      0) echo "$key: SMART reading saved"; took=1 ;;
      4) echo "$key: in standby, not woken; will try again next hour" ;;
      3) echo "$key: wake policy is not allow-scheduled; no SMART reading" >&2 ;;
      *) echo "$key: SMART reading failed: $(tail -n 1 <<<"$rerr")" >&2 ;;
    esac
  done <<<"$readings"
  if ((took)); then
    aargs=(--state-dir "$state"); [[ -z $config_file ]] || aargs=(--config "$config_file" "${aargs[@]}")
    bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch.sh" "${aargs[@]}" alerts >/dev/null || echo 'Threshold alerts failed after the scheduled readings' >&2
  fi
  # Only the schedule and hours leave the subshell; secrets in the config are never printed.
  sched=$(bash -c 'declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=(); SELFTEST_HOURS=; source "$1" >/dev/null 2>&1 </dev/null || exit 1
                   printf "%s\n" "${SELFTEST_HOURS:-2-6}"; for k in "${!SELFTEST_SCHEDULE[@]}"; do printf "%s\t%s\n" "$k" "${SELFTEST_SCHEDULE[$k]}"; done' _ "$cfg") || {
    echo "Cannot evaluate SELFTEST_SCHEDULE from $cfg; no scheduled self-tests" >&2; exit 1; }
  hours=$(head -n 1 <<<"$sched")
  [[ $hours =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]] && ((10#${BASH_REMATCH[1]} <= 23 && 10#${BASH_REMATCH[2]} <= 24)) || {
    echo 'Invalid SELFTEST_HOURS: use START-END in local hours, e.g. 2-6' >&2; exit 1; }
  h_from=$((10#${BASH_REMATCH[1]})) h_to=$((10#${BASH_REMATCH[2]}))
  entries=$(tail -n +2 <<<"$sched")
  if [[ -z $entries ]]; then echo 'SELFTEST_SCHEDULE is empty; no scheduled self-tests'; exit 0; fi
  hour=$((10#$(date -d "@$now" +%H)))
  if ((h_from <= h_to ? (hour < h_from || hour >= h_to) : (hour < h_from && hour >= h_to))); then
    echo "Outside SELFTEST_HOURS ($hours); no self-test started"; exit 0
  fi
  [[ ! -e $log ]] || log_compatible || { echo 'Incompatible self-test log header' >&2; exit 1; }
  last_event() { # device type events... -> newest timestamp or empty
    local d=$1 t=$2; shift 2
    [[ -s $log ]] || return 0
    awk -F '\t' -v d="$d" -v t="$t" -v ev=" $* " 'NR>1 && $2==d && $5==t && index(ev, " " $6 " ") {last=$1} END {print last}' "$log"
  }
  started_one=0
  while IFS=$'\t' read -r key spec; do
    [[ -n $key ]] || continue
    if ! valid_dev_path "$key"; then echo "SELFTEST_SCHEDULE key must be a /dev path: $key" >&2; continue; fi
    # A kernel name can point to another disk after a reboot; never schedule on it.
    if volatile_name "$key"; then
      echo "SELFTEST_SCHEDULE key $key is a kernel name that can change after a reboot; use its /dev/disk/by-id path (disk-watch.sh devices)" >&2; continue
    fi
    declare -A every=()
    ok=1
    for tok in $spec; do
      if [[ $tok =~ ^(short|long):([1-9][0-9]{0,3})$ ]]; then every[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; else ok=0; fi
    done
    if ((!ok || ${#every[@]} == 0)); then echo "Invalid SELFTEST_SCHEDULE for $key: use e.g. \"short:7 long:30\" (days)" >&2; unset every; continue; fi
    # One test per disk per run, and never while a test on that path is still open.
    open=$(summary | awk -F '\t' -v d="$key" '$2==d && ($6=="pending" || $6=="running" || $6=="unavailable")' || true)
    if [[ -n $open ]]; then echo "$key: a self-test is still open; nothing started"; unset every; continue; fi
    due=''
    for t in long short; do
      [[ -n ${every[$t]-} ]] || continue
      # A long test also covers a short one; a failed attempt is retried after a day.
      if [[ $t == short ]]; then ok_types='short long'; else ok_types=long; fi
      last_ok=0 last_try=0
      for tt in $ok_types; do
        e=$(epoch_of "$(last_event "$key" "$tt" started)"); ((e > last_ok)) && last_ok=$e
      done
      e=$(epoch_of "$(last_event "$key" "$t" started start_failed)"); last_try=$e
      if ((now - last_ok >= every[$t] * 86400 && now - last_try >= 86400)); then due=$t; break; fi
    done
    unset every
    [[ -n $due ]] || { echo "$key: no self-test due"; continue; }
    echo "$key: $due self-test due"
    bash "${self[@]}" start --device "$key" --type "$due" --scheduled "${common[@]}" || echo "$key: scheduled $due self-test not started" >&2
    started_one=1
  done <<<"$entries"
  ((started_one)) || true
  exit 0
fi

# ---- Everything below may contact a disk.
health_helper="$(dirname "${BASH_SOURCE[0]}")/disk-watch-health.sh"
# Wake policy (#28) is evaluated by the health helper so both share one implementation.
policy_for() { # path -> policy on stdout, or failure
  local args=(policy --device "$1" --state-dir "$state") out line p
  [[ -z $config_file ]] || args+=(--config "$config_file")
  out=$(bash "$health_helper" "${args[@]}" 2>&1) || return 1
  line=$(grep -F "Effective policy for $1: " <<<"$out" | tail -n 1 || true)
  p=${line#"Effective policy for $1: "}; p=${p%% *}
  [[ $p =~ ^(never-wake|allow-wake-on-demand|allow-scheduled)$ ]] || return 1
  printf '%s\n' "$p"
}
if [[ $action == check && ! -s $log ]]; then echo 'No self-tests recorded; nothing to check.'; exit 0; fi
command -v smartctl >/dev/null || { echo 'smartctl (smartmontools) is required for self-tests' >&2; exit 1; }
if [[ $action == start ]]; then
  policy=$(policy_for "$device") || { echo 'Wake policy cannot be evaluated; refusing self-test (no smartctl was run)' >&2; exit 1; }
  if [[ $policy == never-wake ]] || { ((scheduled)) && [[ $policy != allow-scheduled ]]; }; then
    echo "Refusing self-test of $device: wake policy is $policy; no smartctl was run" >&2
    exit 3
  fi
  if ((scheduled)) && [[ ! -e $device ]]; then echo "Skipping scheduled self-test: $device is not present"; exit 0; fi
fi

# Private log and lock; refuse symlinked or hard-linked targets before any disk access.
targets_safe || { echo 'Unsafe self-test storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
log_compatible || { echo 'Incompatible self-test log header; refusing to append' >&2; exit 1; }
umask 077
mkdir -p -- "$dir"
targets_safe || { echo 'Unsafe self-test storage path (symlink, hard link or non-regular file)' >&2; exit 1; }
# One self-test command at a time on this host: no two starts can race on a drive.
exec 9>>"$lock"
flock -n 9 || { echo 'Another self-test command is running; try again later' >&2; exit 1; }

stamp() { date -u -d "@${DISK_WATCH_NOW_EPOCH:-$(date +%s)}" +%Y-%m-%dT%H:%M:%SZ; }  # DISK_WATCH_NOW_EPOCH: test clock
clean() { local v=${1//[$'\t\n\r']/ }; printf '%s' "${v:0:180}"; }
record() { # device id model type event detail
  targets_safe || { echo 'Unsafe self-test storage path; result not logged' >&2; return 1; }
  [[ -s $log ]] || printf '%s\n' "$log_header" > "$log"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(stamp)" "$(clean "$1")" "$(clean "$2")" "$(clean "$3")" "$4" "$5" "$(clean "$6")" >> "$log"
  chmod 600 -- "$log"
}
# Same identity rules as health snapshots: serial first, then a full WWN; never a /dev path.
disk_id() {
  local serial wwn
  serial=$(awk -F: 'tolower($1) ~ /^[[:space:]]*serial[[:space:]]+number[[:space:]]*$/ {sub(/^[[:space:]]+/, "", $2); sub(/[[:space:]]+$/, "", $2); s=tolower($2); compact=s; gsub(/[-:._\/[:space:]]/, "", compact); if (s=="unknown" || s=="unavailable" || s=="none" || s=="n/a" || s=="not available" || s=="not specified" || s=="to be filled by o.e.m." || compact ~ /^0+$/ || compact ~ /^f+$/) exit; print $2; exit}' <<<"$1")
  wwn=$(awk -F: 'tolower($1) ~ /^[[:space:]]*(lu[[:space:]]+)?wwn[[:space:]]+device[[:space:]]+id[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2); if (length($2)==16 && $2 ~ /^[[:xdigit:]]+$/ && $2 !~ /^0+$/ && tolower($2) !~ /^f+$/) {print tolower($2); exit}}' <<<"$1")
  if [[ -n $serial ]]; then printf '%s\n' "$serial"; elif [[ -n $wwn ]]; then printf 'wwn:%s\n' "$wwn"; fi
}
disk_model() { awk -F: '/^(Device Model|Model Number|Product):/ {sub(/^[[:space:]]+/, "", $2); print $2; exit}' <<<"$1"; }
in_progress() { grep -Eq 'Self-test routine in progress|^Self-test status:[[:space:]]*(Short|Extended|Vendor)[^:]*in progress|% of test remaining' <<<"$1"; }
# Newest entries of the drive's self-test log (ATA "# 1 ...", NVMe " 0 Short ..."),
# without the position number so a shifted entry compares equal.
log_entries() {
  awk '/^#[[:space:]]*[0-9]+[[:space:]]/ || /^[[:space:]]*[0-9]+[[:space:]]+(Short|Extended|Long|Vendor)/ {
         sub(/^#?[[:space:]]*[0-9]+[[:space:]]+/, ""); gsub(/[[:space:]]+/, " "); print; if (++n==2) exit }' <<<"$1"
}
entry_hash() { [[ -n $1 ]] && printf '%s' "$1" | cksum | cut -d' ' -f1 || echo none; }
classify() { # log entry text -> state
  case $1 in
    *'Completed without error'*) echo completed ;;
    *[Ii]n' 'progress*) echo running ;;
    *Aborted*|*Interrupted*) echo aborted ;;
    *Completed:*|*[Ff]ailure*|*Fatal*|*[Ff]ailed*) echo failed ;;
    *) echo unavailable ;;
  esac
}

if [[ $action == start ]]; then
  # A scheduled refusal after the disk was contacted is logged, so the scheduler
  # waits a day instead of probing the disk again every hour.
  scheduled_refusal() { ((scheduled)) && record "$device" "${id:-$device}" "${model:-unavailable}" "$type" start_failed "refused by checks" || true; }
  id='' model=''
  echo "SMART check of $device may wake the disk" >&2
  probe_status=0
  raw=$(smartctl -i -c -l selftest -- "$device" 2>&1) || probe_status=$?
  if ((probe_status & 3)); then
    echo "Cannot identify $device (smartctl exit mask $probe_status); no self-test started" >&2
    scheduled_refusal; exit 1
  fi
  model=$(disk_model "$raw")
  id=$(disk_id "$raw")
  [[ -n $id ]] || { echo "Refusing self-test of $device: no reliable serial or WWN, so results could not be tied to this disk" >&2; scheduled_refusal; exit 1; }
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
    scheduled_refusal; exit 1
  fi
  if grep -Eq '^SMART support is:[[:space:]]*Disabled' <<<"$raw"; then
    echo "Refusing self-test of $device ($id): SMART is disabled on the drive (enable it with smartctl -s on first)" >&2; scheduled_refusal; exit 1
  fi
  if in_progress "$raw"; then
    echo "Refusing self-test of $device ($id): a self-test is already in progress; starting another would abort it" >&2; scheduled_refusal; exit 1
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
  # The newest log entry before the start lets "check" tell a new result from an old one.
  baseline=$(entry_hash "$(log_entries "$raw" | head -n 1)")
  start_status=0
  out=$(smartctl -t "$type" -- "$device" 2>&1) || start_status=$?
  if ((start_status & 7)); then
    record "$device" "$id" "${model:-unavailable}" "$type" start_failed "smartctl exit mask $start_status" || true
    echo "smartctl could not start the $type self-test on $device (exit mask $start_status):" >&2
    tail -n 5 <<<"$out" >&2
    exit 1
  fi
  record "$device" "$id" "${model:-unavailable}" "$type" started "baseline=$baseline${minutes:+ expected_minutes=$minutes}"
  echo "Started $type self-test on $id. Check progress with: disk-watch.sh smart-test check"
  exit 0
fi

# ---- check: reconcile tests that are still open (after restarts too).
notify_mode=problems host=''
cfg=${config_file:-${DISK_WATCH_CONFIG:-/etc/disk-watch.conf}}
if [[ -r $cfg ]]; then
  # Only these two values leave the subshell; secrets in the config are never printed.
  conf=$(bash -c 'declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=(); SELFTEST_NOTIFY=; HOST_LABEL=; source "$1" >/dev/null 2>&1 </dev/null; printf "%s\t%s" "${SELFTEST_NOTIFY:-problems}" "$HOST_LABEL"' _ "$cfg" || printf 'problems\t')
  IFS=$'\t' read -r notify_mode host <<<"$conf" || true
fi
[[ $notify_mode =~ ^(problems|all|off)$ ]] || { echo "Invalid SELFTEST_NOTIFY: use problems, all or off" >&2; exit 1; }
notify() { # subject body
  [[ $notify_mode != off ]] || return 0
  local args=(); [[ -z $config_file ]] || args+=(--config "$config_file")
  printf '%s\n%s\n' "$1" "$2" | bash "$(dirname "${BASH_SOURCE[0]}")/disk-watch.sh" "${args[@]}" message ||
    echo "Notification failed for: $1" >&2
}
[[ -n $host ]] || host=$(hostname -s 2>/dev/null || echo host)
checked=0
while IFS=$'\t' read -r id dev model ttype started st det at; do
  open_state "$st" || continue
  [[ -z $device || $device == "$id" || $device == "$dev" ]] || continue
  checked=$((checked + 1))
  baseline=$(sed -n 's/.*baseline=\([0-9a-z]*\).*/\1/p' <<<"$det")
  [[ -n $baseline ]] || baseline=$(awk -F '\t' -v i="$id" '$3==i && $6=="started" {b=$7} END {print b}' "$log" | sed -n 's/.*baseline=\([0-9a-z]*\).*/\1/p')
  set_state() { # new-state detail; records only changes
    if [[ $1 != "$st" || ( $1 == unavailable && $2 != "$det" ) ]]; then
      record "$dev" "$id" "$model" "$ttype" "$1" "$2"
    fi
    echo "$id ($dev): $1${2:+ - $2}"
  }
  if ! valid_dev_path "$dev"; then set_state unavailable 'recorded device path is not usable'; continue; fi
  if ! p=$(policy_for "$dev"); then set_state unavailable 'wake policy cannot be evaluated; disk not contacted'; continue; fi
  if [[ $p == never-wake ]]; then set_state unavailable 'wake policy is never-wake; disk not contacted'; continue; fi
  # -n standby: a drive in standby is not testing, and is never woken to read a result.
  rc=0; raw=$(smartctl -n standby -i -c -l selftest -- "$dev" 2>&1) || rc=$?
  if grep -Eq 'Device is in (STANDBY|SLEEP)' <<<"$raw"; then
    echo "$id ($dev): $st - disk in standby, not woken; will check again later"; continue
  fi
  if ((rc & 3)); then set_state unavailable "cannot read $dev (smartctl exit mask $rc)"; continue; fi
  now_id=$(disk_id "$raw")
  if [[ $now_id != "$id" ]]; then
    set_state unavailable "$dev now shows ${now_id:-a disk without stable ID}; result not taken from another disk"; continue
  fi
  if in_progress "$raw"; then
    progress=$(grep -Eo '[0-9]+% of test remaining|\([0-9]+% completed\)' <<<"$raw" | head -n 1 | tr -d '()' || true)
    set_state running "$progress"; continue
  fi
  mapfile -t entries < <(log_entries "$raw")
  top=${entries[0]-} second=${entries[1]-}
  if [[ -n $top && ( $(entry_hash "$top") != "$baseline" || ( -n $second && $(entry_hash "$second") == "$baseline" ) ) ]]; then
    new=$(classify "$top")
    [[ $new != unavailable ]] || { set_state unavailable "unrecognised result: $top"; continue; }
    set_state "$new" "$top"
    if [[ $new == failed || $new == aborted || $notify_mode == all ]]; then
      notify "SMART SELF-TEST $(tr '[:lower:]' '[:upper:]' <<<"$new") - $host - $id" "SMART $ttype self-test on $host
Disk: $id ($model) at $dev
Started: $started
Result: $new
Drive log: $top

Details: smartctl -l selftest $dev"
    fi
  else
    # Not running and no new log entry: the test was lost (reset, power loss, unplug).
    set_state aborted 'not running and no new entry in the drive self-test log (reset, power loss or disconnect)'
    notify "SMART SELF-TEST ABORTED - $host - $id" "SMART $ttype self-test on $host
Disk: $id ($model) at $dev
Started: $started
The drive is not testing and logged no result: the test was probably interrupted by a reset, power loss or disconnect.

Details: smartctl -l selftest $dev"
  fi
done < <(summary)
((checked)) || echo 'No pending self-tests.'
