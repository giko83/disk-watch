# Disconnect, reconnect and reset events (#29)

`disk-watch.sh scan` (and `check`) now also classifies lines from the same kernel-journal read it already performs. No extra command, dependency or device probe is used.

| Kind | Recognised kernel messages |
| --- | --- |
| DISCONNECT | `usb X-Y: USB disconnect`, `ataN: SATA link down`, `nvme nvmeN: controller is down` / `Removing after probe failure` |
| RESET | `ataN: hard/soft resetting link`, `COMRESET failed`, `usb X-Y: reset ... USB device number`, `nvme nvmeN: resetting controller` |
| RECONNECT | `usb X-Y: new ... USB device number`, `ataN: SATA link up`, `nvme nvmeN: pci function` |

Events are tracked per **controller node** (`ata:3`, `usb:2-1`, `nvme:nvme0`), not per `/dev/sdX`, because the latter changes on reconnect.

## Deduplication and noise control

- A node already known as down is not announced again; a repeated disconnect is silent until it comes back.
- A reconnect is reported only if the node was recorded as down (or went down in the same scan). A link-up after boot or after a reset is not an event, so reboots do not generate a message per disk.
- Resets are reported at most once per `TOPOLOGY_RESET_COOLDOWN_MINUTES` (default 30) per node; repeated lines in one scan collapse to `xN`.
- State is stored in `<state>/topology.state` (mode 600) and, like the journal cursor, is written only after the notification is accepted, so a failed delivery is retried.

## Which disk? (confidence)

The kernel does not name the disk on link events. Disk Watch shows an ID only when evidence is recorded: the node resolves to a `/dev/sdX` (for USB, through `scsi hostN: usb-storage X-Y` and `sd N:...: [sdX]` lines in the same scan) or `/dev/nvmeN`, and **exactly one** ID in your saved SMART snapshots used that path. The result is labelled `confidence: low` because device names can change. If there is no snapshot, several IDs match, or no mapping exists (typical for SATA `ataN`), the disk is `unknown`; no guess is made.

## Limits

Tested with mocked journal fixtures for SATA, USB and NVMe (`bash tests/test-events.sh`); not validated on real hardware, real hotplug sequences, or all kernel message variants. Messages differ between kernel versions and bridges. Reconnects in a later scan are matched by node name only. USB and SATA `ataN` names can be renumbered by the kernel after a reboot. Raw alerts via `PATTERN` are unchanged; disconnect/reset events can also be sent when `PATTERN` does not match. Not covered: NVMe namespace multipath, udev rules and mapping `ataN` to disks.
