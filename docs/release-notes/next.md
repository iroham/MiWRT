# MiWRT (next)

Notes for the release after 2.3.1. Rename this file to `v<version>.md` before the tag.

## Fixed

- BE7000: **Wi-Fi fixes that the driver release of the OpenWrt base (backports 7.2) does not have yet**, as OpenWrt packaged them for its main branch or from Linux 7.3. All of them are upstream fixes; none changes a setting.
  - mac80211, with encapsulation offload (used by both radios): frames that a station's queue still held after it lost its authorisation went out after its disassociation, and a frame of a station that uses encryption but has no key, or a tainted one, was not dropped. The band of these frames is set, so their rates are chosen for the right band.
  - mac80211: a peer's oversized fragments can no longer overflow the length counter of the defragmentation buffer and crash the kernel. Use-after-free bugs fixed when an AP removes a station (power-save delivery work, the block-ack timer) and when a channel context is switched in place. The TXQ scheduler no longer skips a queue after an AC was over its airtime limit; the RTS threshold reaches the driver of a single-radio device; no airtime estimate (and no warning) for rate widths it cannot handle.
  - 2.4 GHz driver (ath11k): 17 fixes merged in Linux from July to October 2026, among them a crash in `ath11k_dp_rx_tid_del_func()`, stations refused after a radio restart because the station count was not reset, over-reads of firmware events and several leaks; also short management frames are rejected and an error path no longer leaks.
  - Both Qualcomm drivers: the firmware's MAC/PHY capability list was copied past the end of its buffer when the firmware sent shorter entries than the driver expects (CVE-2026-90398, CVE-2026-90399).
  - 5 GHz driver (ath12k): encrypted EAPOL frames, which carry the group key renewal, are handed to the firmware in the layout it can encrypt. With the old layout every client dropped them; that is why MiWRT switches the daily renewal off on 5 GHz. The renewal stays off for now, until the fix has been tried on a router.
- BE7000: **AmneziaWG kernel module updated** (it is in the image) to the upstream version of 13 November 2026 (configurations with negative or oversized junk packet sizes are refused instead of overflowing), with two WireGuard fixes from Linux that AmneziaWG does not carry yet: a handshake answer processed by two threads with a new initiation in between could open a second session from the same handshake, and the padding of a packet could go out with old kernel memory in it when its head had to be enlarged.

## Good to know

- The Redmi AC2100 is not affected by these changes: it uses the Wi-Fi drivers of OpenWrt 25.12.6 as they are (MediaTek), and MiWRT does not build AmneziaWG for it.
