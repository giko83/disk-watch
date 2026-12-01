#!/usr/bin/env bash
# Offline disconnect/reset classification tests (#29): mocked journal and sendmail.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/disk-watch.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/state/health"
cat > "$TMP/bin/journalctl" <<MOCK
#!/usr/bin/env bash
if [[ \${1:-} == -k && \$* == *"-n 1"* ]]; then echo '-- cursor: c0'; exit 0; fi
cat "$TMP/journal"; echo '-- cursor: '"\$(cat "$TMP/next_cursor")"
MOCK
cat > "$TMP/bin/sendmail" <<MOCK
#!/usr/bin/env bash
[[ -z \${MOCK_SEND_FAIL:-} ]] || exit 1
n=\$(ls "$TMP"/mail.* 2>/dev/null | wc -l)
cat > "$TMP/mail.\$((n+1))"
MOCK
for t in smartctl logger; do printf '#!/usr/bin/env bash\necho %s >> "%s/forbidden"\n' "$t" "$TMP" > "$TMP/bin/$t"; done
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/logger"
chmod +x "$TMP"/bin/*
export PATH="$TMP/bin:$PATH"
printf 'HOST_LABEL=testhost\nTRANSPORT=mail\n' > "$TMP/conf"
H=$'timestamp_utc\tdevice\tid\tmodel\thealth\ttemperature_c\tpower_on_hours\treallocated\tpending\tmedia_errors\tgb_written\twear_percent\tlast_test'
snap() { printf '2026-11-01T00:00:00Z\t%s\t%s\tM\tpassed\t30\t1\t0\t0\t0\tunavailable\t1\tunavailable\n' "$1" "$2"; }
{ echo "$H"; snap /dev/sdb SER-B; snap /dev/nvme0 NVME-1; snap /dev/sdc SER-C1; snap /dev/sdc SER-C2; } > "$TMP/state/health/snapshots.tsv"
k() { printf '2026-11-30T10:00:00+0100 testhost kernel: %s\n' "$1"; }
cursor=0
scan() { # NOW lines...
  local now=$1; shift
  : > "$TMP/journal"; for l in "$@"; do k "$l" >> "$TMP/journal"; done
  cursor=$((cursor+1)); echo "c$cursor" > "$TMP/next_cursor"
  DISK_WATCH_NOW_EPOCH=$now bash "$SCRIPT" --config "$TMP/conf" --state-dir "$TMP/state" scan
}
mails() { ls "$TMP"/mail.* 2>/dev/null | wc -l; }
bash "$SCRIPT" --config "$TMP/conf" --state-dir "$TMP/state" init >/dev/null

# Boot-style link-up without a prior disconnect is not an event.
scan 1000 'ata3: SATA link up 6.0 Gbps (SStatus 133 SControl 300)' 'usb 2-1: new SuperSpeed USB device number 2 using xhci_hcd'
[[ $(mails) -eq 0 ]] || fail 'boot link-up notified'

# USB disconnect: reported, no snapshot evidence -> unknown disk.
scan 2000 'usb 2-1: USB disconnect, device number 2'
[[ $(mails) -eq 1 ]] || fail 'USB disconnect not notified'
grep -Fq '[DISCONNECT] usb:2-1 x1 - disk: unknown' "$TMP/mail.1" || { cat "$TMP/mail.1"; fail 'USB disconnect text'; }
# Same condition again: deduplicated.
scan 2100 'usb 2-1: USB disconnect, device number 2'
[[ $(mails) -eq 1 ]] || fail 'repeated disconnect not deduplicated'
# Reconnect with explicit USB->SCSI host->sdb evidence and a unique saved path.
scan 3000 'usb 2-1: new SuperSpeed USB device number 4 using xhci_hcd' 'scsi host6: usb-storage 2-1:1.0' 'sd 6:0:0:0: [sdb] Attached SCSI disk'
grep -Fq '[RECONNECT] usb:2-1 - disk: SER-B (confidence: low' "$TMP/mail.2" || { cat "$TMP/mail.2"; fail 'reconnect attribution'; }
scan 3100 'usb 2-1: new SuperSpeed USB device number 5 using xhci_hcd'
[[ $(mails) -eq 2 ]] || fail 'reconnect repeated after state cleared'

# SATA reset: one event, not mistaken for reconnect; cooldown, then re-notified.
scan 4000 'ata3: hard resetting link' 'ata3: hard resetting link' 'ata3: SATA link up 6.0 Gbps (SStatus 133 SControl 300)'
grep -Fq '[RESET] ata:3 x2 - disk: unknown' "$TMP/mail.3" || { cat "$TMP/mail.3"; fail 'SATA reset'; }
! grep -q RECONNECT "$TMP/mail.3" || fail 'reset link-up reported as reconnect'
scan 4600 'ata3: hard resetting link'
[[ $(mails) -eq 3 ]] || fail 'reset inside cooldown notified'
scan $((4000+1800)) 'ata3: hard resetting link'
[[ $(mails) -eq 4 ]] || fail 'reset after cooldown not notified'

# NVMe disconnect maps to /dev/nvme0 only through the saved snapshot path.
scan 7000 'nvme nvme0: controller is down; will reset: CSTS=0xffffffff' 'nvme nvme1: controller is down'
grep -Fq '[DISCONNECT] nvme:nvme0 x1 - disk: NVME-1 (confidence: low' "$TMP/mail.5" || { cat "$TMP/mail.5"; fail 'NVMe attribution'; }
grep -Fq '[DISCONNECT] nvme:nvme1 x1 - disk: unknown (/dev/nvme1 has no saved snapshot)' "$TMP/mail.5" || fail 'NVMe without evidence must be unknown'

# Ambiguous saved path is never attributed.
scan 8000 'usb 3-2: USB disconnect, device number 3' 'scsi host9: usb-storage 3-2:1.0' 'sd 9:0:0:0: [sdc] Attached SCSI disk'
grep -Fq 'disk: unknown (/dev/sdc matches several saved IDs)' "$TMP/mail.6" || { cat "$TMP/mail.6"; fail 'ambiguous ID attributed'; }

# Flap inside one scan, and raw alerts keep their original text.
scan 9000 'usb 4-1: USB disconnect, device number 7' 'usb 4-1: new high-speed USB device number 8 using xhci_hcd' 'blk_update_request: I/O error, dev sdb, sector 1'
grep -Fq 'New kernel disk/storage errors on testhost:' "$TMP/mail.7" || fail 'raw alert body changed'
grep -Fq '[DISCONNECT] usb:4-1' "$TMP/mail.7" && grep -Fq '[RECONNECT] usb:4-1' "$TMP/mail.7" || fail 'flap not reported'

# Unrelated lines do not notify; failed delivery keeps cursor and state for retry.
before=$(mails); scan 9100 'EXT4-fs (sda1): mounted filesystem'
[[ $(mails) -eq $before ]] || fail 'unrelated line notified'
cur_before=$(cat "$TMP/state/kernel.cursor"); st_before=$(cat "$TMP/state/topology.state")
! MOCK_SEND_FAIL=1 scan 9200 'usb 5-1: USB disconnect, device number 9' >/dev/null 2>&1 || fail 'failed delivery reported success'
[[ $(cat "$TMP/state/kernel.cursor") == "$cur_before" && $(cat "$TMP/state/topology.state") == "$st_before" ]] || fail 'cursor/state advanced after failed delivery'
scan 9201 'usb 5-1: USB disconnect, device number 9' >/dev/null
grep -Fq 'usb:5-1' "$TMP/mail.$(mails)" || fail 'event not retried'
[[ ! -e $TMP/forbidden ]] || fail 'hardware tool invoked'
echo 'PASS: SATA/USB/NVMe disconnect, reconnect and reset classification, dedup, uncertain attribution and retry (offline)'
