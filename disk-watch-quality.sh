#!/usr/bin/env bash
# Disk Watch quality report (#106): trend of saved SMART counters and a weighted
# data-loss risk score. Reads saved history only; never calls smartctl.
set -euo pipefail
export LC_ALL=C
help() {
cat <<'HELP'
Usage: disk-watch.sh quality [--device ID|PATH] [--format text|tsv|jsonl]
  Per disk: current SMART counters, change over 7/30/90 days, usage, and a
  0-100 risk score with the items that make it up. Uses only saved readings
  (health/snapshots.tsv and health/counters.tsv); no disk is contacted.
Options:
  --device ID|PATH   Only this disk (saved ID or recorded /dev path)
  --format           text (default), tsv or jsonl
  --config FILE      Config with QUALITY_WEIGHT_* overrides (default /etc/disk-watch.conf)
  --state-dir DIR    Override state storage
The score is a heuristic: a disk with a low score can still fail without warning.
HELP
}
state=${DISK_WATCH_STATE_DIR:-/var/lib/disk-watch}
format=text device='' config_file=''
while (($#)); do
  case $1 in
    --help|-h) help; exit 0 ;;
    --device|--format|--config|--state-dir)
      (($# >= 2)) && [[ -n $2 ]] || { echo "Missing value: $1" >&2; exit 2; }
      case $1 in --device) device=$2;; --format) format=$2;; --config) config_file=$2;; --state-dir) state=$2;; esac
      shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ $format =~ ^(text|tsv|jsonl)$ ]] || { echo 'Use --format text|tsv|jsonl' >&2; exit 2; }
snapshots="$state/health/snapshots.tsv" counters="$state/health/counters.tsv"
counters_header=$'timestamp_utc\tid\tdevice\thealth\tpower_on_hours\tpower_cycles\treallocated\treported_uncorrect\tcommand_timeout\tpending\toffline_uncorrectable\tudma_crc_errors\tmedia_errors\tavailable_spare\tspare_threshold\tcritical_warning\twear_percent\twritten_gb'
if [[ -s $counters ]]; then
  IFS= read -r first < "$counters" || true
  [[ $first == "$counters_header" ]] || { echo 'Unknown format of health/counters.tsv; cannot report quality' >&2; exit 1; }
fi

# Weights: points per unit (per sector, error or growth step). Overridable in the config.
declare -A W=([PENDING]=10 [OFFLINE_UNCORRECTABLE]=10 [REPORTED_UNCORRECT]=5 [MEDIA_ERRORS]=10
  [REALLOCATED]=1 [REALLOCATED_GROWTH]=5 [COMMAND_TIMEOUT_GROWTH]=1 [UDMA_CRC_GROWTH]=1
  [CRITICAL_WARNING]=50 [SPARE_BELOW_THRESHOLD]=50 [WEAR]=2)
cfg=${config_file:-${DISK_WATCH_CONFIG:-/etc/disk-watch.conf}}
if [[ -n $config_file && ! -r $cfg ]]; then echo "Cannot read config: $cfg" >&2; exit 1; fi
if [[ -r $cfg ]]; then
  # Only QUALITY_WEIGHT_* values leave the subshell; secrets are never printed.
  overrides=$(bash -c 'declare -A ALERT_DEVICE_THRESHOLDS=() WAKE_POLICY=() SELFTEST_SCHEDULE=() SMART_READINGS=(); source "$1" >/dev/null 2>&1 </dev/null || exit 1
                       for v in ${!QUALITY_WEIGHT_*}; do printf "%s\t%s\n" "${v#QUALITY_WEIGHT_}" "${!v}"; done' _ "$cfg") || {
    echo "Cannot evaluate QUALITY_WEIGHT_* from $cfg" >&2; exit 1; }
  while IFS=$'\t' read -r k v; do
    [[ -n $k ]] || continue
    [[ -n ${W[$k]+x} ]] || { echo "Unknown setting QUALITY_WEIGHT_$k" >&2; exit 1; }
    [[ $v =~ ^[0-9]{1,3}$ ]] && ((10#$v <= 100)) || { echo "QUALITY_WEIGHT_$k must be an integer from 0 to 100" >&2; exit 1; }
    W[$k]=$((10#$v))
  done <<<"$overrides"
fi
weights=''
for k in "${!W[@]}"; do weights+="$k=${W[$k]} "; done
now=${DISK_WATCH_NOW_EPOCH:-$(date +%s)}
[[ $now =~ ^[0-9]+$ ]] || { echo 'Invalid DISK_WATCH_NOW_EPOCH' >&2; exit 1; }

if [[ ! -s $snapshots && ! -s $counters ]]; then
  [[ $format != text ]] || echo 'No saved SMART readings; nothing to score. See SMART_READINGS in docs/quality.md.'
  exit 0
fi

# 1. Normalize both files to one row per (id, time). Snapshots give the older
#    history and the model; a counters row for the same reading replaces it.
#    Fields: id ts device model health hours cycles realloc uncorrect timeout
#            pending offline crc media spare spare_thr crit wear written_gb
merged=$(awk -F '\t' -v OFS='\t' '
  FILENAME==ARGV[1] {
    if (FNR==1 || NF<13) next
    model[$3]=$4; k=$3 SUBSEP $1
    row[k]=$3 OFS $1 OFS $2 OFS $4 OFS $5 OFS $7 OFS "unavailable" OFS $8 OFS "unavailable" OFS "unavailable" OFS $9 OFS "unavailable" OFS "unavailable" OFS $10 OFS "unavailable" OFS "unavailable" OFS "unavailable" OFS $12 OFS $11
    next
  }
  FNR==1 || NF!=18 { next }
  { k=$2 SUBSEP $1; m=($2 in model ? model[$2] : "unavailable")
    row[k]=$2 OFS $1 OFS $3 OFS m; for (i=4;i<=18;i++) row[k]=row[k] OFS $i }
  END { for (k in row) print row[k] }
' "$([[ -s $snapshots ]] && echo "$snapshots" || echo /dev/null)" "$([[ -s $counters ]] && echo "$counters" || echo /dev/null)" | sort -t $'\t' -k1,1 -k2,2)
[[ -z $device ]] || merged=$(awk -F '\t' -v d="$device" '$1==d || $3==d' <<<"$merged")
[[ -n $merged ]] || { [[ $format != text ]] || echo "No saved SMART readings for ${device:-any disk}."; exit 0; }

# 2. Per disk: latest values, change over 7/30/90 days, risk score.
awk -F '\t' -v now="$now" -v fmt="$format" -v weights="$weights" '
  function epoch(ts,   y,m,d,h,mi,sec,era,yoe,doy,doe) {
    y=substr(ts,1,4)+0; m=substr(ts,6,2)+0; d=substr(ts,9,2)+0
    h=substr(ts,12,2)+0; mi=substr(ts,15,2)+0; sec=substr(ts,18,2)+0
    if (m<=2) y--
    era=int(y/400); yoe=y-era*400
    doy=int((153*(m+(m>2?-3:9))+2)/5)+d-1
    doe=yoe*365+int(yoe/4)-int(yoe/100)+doy
    return (era*146097+doe-719468)*86400+h*3600+mi*60+sec
  }
  function isnum(v) { return v ~ /^[0-9]+(\.[0-9]+)?$/ }
  function fmtnum(v) { return (v ~ /\./) ? sprintf("%.1f", v) : v }
  # Change of metric c over the last w days for the current disk.
  # Baseline: newest reading at or before the window start; otherwise the
  # oldest reading inside the window, marked partial ("~").
  function delta(c, w,   start, i, b, partial, last) {
    last=val[n, c]
    if (!isnum(last)) return "unavailable"
    start=now-w*86400; b=""; partial=0
    for (i=1;i<n;i++) if (t[i]<=start && isnum(val[i,c])) b=val[i,c]
    if (b=="") { for (i=1;i<n;i++) if (t[i]>start && isnum(val[i,c])) { b=val[i,c]; partial=1; break } }
    if (b=="") return "unavailable"
    if (last+0 < b+0) return "reset"
    return "+" fmtnum(last-b) (partial ? "~" : "")
  }
  function growth(c, w,   d) { d=delta(c, w); sub(/~$/, "", d); return (d ~ /^\+/) ? substr(d,2)+0 : "" }
  function add(points, cap, text) {
    if (points<=0) return
    if (points>cap) points=cap
    score+=points; items=items (items==""?"":"; ") "+" points " " text
  }
  function json(v) { gsub(/\\/, "\\\\", v); gsub(/"/, "\\\"", v); return "\"" v "\"" }
  function flush(   last, i, c, rating, known, age, stale, line, j) {
    if (n==0) return
    last=n; score=0; items=""; known=0
    for (c=5;c<=19;c++) if (isnum(val[last,c])) known++
    if (val[last,5]=="failed") { score=100; items="+100 firmware health FAILED" }
    else {
      if (isnum(val[last,11])) add(val[last,11]*wt["PENDING"], 40, "pending sectors=" val[last,11])
      if (isnum(val[last,12])) add(val[last,12]*wt["OFFLINE_UNCORRECTABLE"], 40, "offline uncorrectable=" val[last,12])
      if (isnum(val[last,9]))  add(val[last,9]*wt["REPORTED_UNCORRECT"], 30, "reported uncorrectable=" val[last,9])
      if (isnum(val[last,14])) add(val[last,14]*wt["MEDIA_ERRORS"], 40, "media/data integrity errors=" val[last,14])
      if (isnum(val[last,8]))  add(val[last,8]*wt["REALLOCATED"], 20, "reallocated sectors=" val[last,8])
      g=growth(8, 30);  if (g!="") add(g*wt["REALLOCATED_GROWTH"], 30, "reallocated +" g " in 30d")
      g=growth(10, 30); if (g!="") add(g*wt["COMMAND_TIMEOUT_GROWTH"], 10, "command timeouts +" g " in 30d")
      g=growth(13, 30); if (g!="") add(g*wt["UDMA_CRC_GROWTH"], 10, "CRC errors +" g " in 30d (cable/bridge, not the media)")
      if (isnum(val[last,17]) && val[last,17]>0) add(wt["CRITICAL_WARNING"], 50, "NVMe critical warning=" val[last,17])
      if (isnum(val[last,15]) && isnum(val[last,16]) && val[last,16]>0 && val[last,15]+0<=val[last,16]+0)
        add(wt["SPARE_BELOW_THRESHOLD"], 50, "available spare " val[last,15] "% <= threshold " val[last,16] "%")
      if (isnum(val[last,18]) && val[last,18]>=80) add((val[last,18]-79)*wt["WEAR"], 40, "wear=" val[last,18] "%")
      if (score>100) score=100
    }
    if (known==0) { score="unavailable"; rating="unavailable" }
    else if (score==0) rating="minimal"; else if (score<20) rating="low"
    else if (score<50) rating="elevated"; else if (score<80) rating="high"; else rating="critical"
    age=int((now-t[last])/86400); stale=(age>7)
    for (j=1;j<=nm;j++) { c=mcol[j]; d7[j]=delta(c,7); d30[j]=delta(c,30); d90[j]=delta(c,90) }
    if (fmt=="tsv") {
      if (!hdr++) { line="id\tdevice\tmodel\treadings\tfirst_reading\tlast_reading\tscore\trating\tscore_items"
        for (j=1;j<=nm;j++) line=line "\t" mname[j] "\t" mname[j] "_7d\t" mname[j] "_30d\t" mname[j] "_90d"; print line }
      line=id "\t" val[last,3] "\t" val[last,4] "\t" n "\t" ts[1] "\t" ts[last] "\t" score "\t" rating "\t" (items==""?"none":items)
      for (j=1;j<=nm;j++) line=line "\t" val[last,mcol[j]] "\t" d7[j] "\t" d30[j] "\t" d90[j]
      print line
    } else if (fmt=="jsonl") {
      line="{\"id\":" json(id) ",\"device\":" json(val[last,3]) ",\"model\":" json(val[last,4]) ",\"readings\":" n ",\"first_reading\":" json(ts[1]) ",\"last_reading\":" json(ts[last]) ",\"score\":" (score=="unavailable"?"null":score) ",\"rating\":" json(rating) ",\"score_items\":" json(items) ",\"counters\":{"
      for (j=1;j<=nm;j++) line=line (j>1?",":"") json(mname[j]) ":{\"now\":" (isnum(val[last,mcol[j]])?val[last,mcol[j]]:"null") ",\"7d\":" json(d7[j]) ",\"30d\":" json(d30[j]) ",\"90d\":" json(d90[j]) "}"
      print line "}}"
    } else {
      printf "Disk: %s (%s) at %s\n", id, val[last,4], val[last,3]
      printf "Readings: %d, from %s to %s%s\n", n, ts[1], ts[last], (stale ? " - STALE: last reading " age " days ago" : "")
      if (score=="unavailable") print "Risk score: unavailable (no usable counters)"
      else printf "Risk score: %d/100 (%s)%s\n", score, rating, (items=="" ? "" : "")
      if (items!="") { m=split(items, parts, "; "); for (j=1;j<=m;j++) printf "  %s\n", parts[j] }
      printf "  %-22s %10s %10s %10s %10s\n", "counter", "now", "7d", "30d", "90d"
      for (j=1;j<=nm;j++) if (isnum(val[last,mcol[j]]) || d90[j]!="unavailable")
        printf "  %-22s %10s %10s %10s %10s\n", mname[j], fmtnum(val[last,mcol[j]]), d7[j], d30[j], d90[j]
      print ""
    }
    n=0
  }
  BEGIN {
    split(weights, wl, " "); for (i in wl) { split(wl[i], kv, "="); wt[kv[1]]=kv[2]+0 }
    nm=split("6 7 8 9 10 11 12 13 14 15 17 18 19", mcol, " ")
    split("power_on_hours power_cycles reallocated reported_uncorrect command_timeout pending offline_uncorrectable udma_crc_errors media_errors available_spare critical_warning wear_percent written_gb", mname, " ")
  }
  $1!=id { flush(); id=$1 }
  { n++; ts[n]=$2; t[n]=epoch($2); for (c=1;c<=NF;c++) val[n,c]=$c }
  END {
    flush()
    if (fmt=="text") print "Heuristic score from saved readings, not a prediction: a disk with a low score can still fail without warning. \"~\" = fewer days of history than the window; \"reset\" = counter went down."
  }
' <<<"$merged"
