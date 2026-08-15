#!/bin/sh
# WCN3990 WiFi: ath10k_snoc must probe EXACTLY ONCE, after the WLAN firmware QMI
# service (WLFW) is up - else the WLAN PD rejects the host-cap (rejected: 90).
# So ath10k_snoc is blacklisted from autoload; load it here after WLFW appears.
# Fails CLOSED: if the MPSS remoteproc, WLFW, or the resulting phy/netdev never
# show up, ath10k_snoc is NOT loaded and this script exits non-zero so systemd
# records a clean failure instead of wedging the WLAN PD until a reboot.

# --- find the MPSS (modem) remoteproc by name, not by a hardcoded index ---
# remoteproc index order depends on adsp/cdsp/mpss probe order and is not
# guaranteed to be remoteproc2 on every boot. Match on the rproc name ("modem",
# observed in a real boot log: "remoteproc remoteproc2: modem is available") or
# on the firmware path containing "modem" (modem.mbn). The 5s retry covers a
# sysfs-not-populated-yet race; no in-tree measurement backs 5s.
RP=
i=0
while [ -z "$RP" ] && [ "$i" -lt 5 ]; do
  for d in /sys/class/remoteproc/remoteproc*; do
    [ -d "$d" ] || continue
    name=$(cat "$d/name" 2>/dev/null)
    fw=$(cat "$d/firmware" 2>/dev/null)
    case "$name $fw" in
      *modem*|*mpss*) RP=$d ;;
    esac
    [ -n "$RP" ] && break
  done
  [ -n "$RP" ] && break
  i=$((i + 1))
  sleep 1
done
if [ -z "$RP" ]; then
  echo "wcn-wifi-bringup: no MPSS/modem remoteproc found under /sys/class/remoteproc" >&2
  exit 1
fi

# --- start the modem if needed, then poll for it actually reaching 'running' ---
# 20 x 1s replaces the old unconditional "sleep 6". No in-tree measurement of
# MPSS PIL boot latency exists; 20s is an arbitrary bound, not evidence-based.
if [ "$(cat "$RP/state" 2>/dev/null)" != running ]; then
  echo start > "$RP/state" 2>/dev/null
  i=0
  while [ "$i" -lt 20 ]; do
    [ "$(cat "$RP/state" 2>/dev/null)" = running ] && break
    i=$((i + 1))
    sleep 1
  done
fi
if [ "$(cat "$RP/state" 2>/dev/null)" != running ]; then
  echo "wcn-wifi-bringup: $RP did not reach 'running' state" >&2
  exit 1
fi

# --- poll qrtr for the WLAN firmware QMI service (WLFW) ---
# 45 x 1s carried over unchanged from the original script. Not backed by any
# in-tree measurement either - it is a guess, same as before, but no longer
# ignored on failure.
found=0
i=0
while [ "$i" -lt 45 ]; do
  if timeout 3 qrtr-lookup 2>/dev/null | grep -qi "ATH10k WLAN firmware"; then
    found=1
    break
  fi
  i=$((i + 1))
  sleep 1
done

if [ "$found" -ne 1 ]; then
  echo "wcn-wifi-bringup: WLFW (ATH10k WLAN firmware) never registered on qrtr; NOT loading ath10k_snoc" >&2
  exit 1
fi

# --- WLFW is up: load the driver exactly once ---
if ! modprobe ath10k_snoc; then
  echo "wcn-wifi-bringup: modprobe ath10k_snoc failed" >&2
  exit 1
fi

# --- verify a phy AND a netdev actually appeared; modprobe rc=0 is not enough ---
# The netdev on this device is named wld0, not wlan0 - systemd's predictable
# naming applies to the WCN3990 platform device - so match wl* rather than the
# literal wlan0. Requiring the netdev too (not just the phy) is what makes this
# an honest readiness check: ath10k can register a phy and still fail to bring
# up an interface. 10 x 1s poll bound, not measured.
up=0
i=0
while [ "$i" -lt 10 ]; do
  if [ -n "$(ls -d /sys/class/net/wl* 2>/dev/null)" ] \
     && [ -n "$(ls /sys/class/ieee80211 2>/dev/null)" ]; then
    up=1
    break
  fi
  i=$((i + 1))
  sleep 1
done

if [ "$up" -ne 1 ]; then
  echo "wcn-wifi-bringup: ath10k_snoc loaded but no phy+netdev appeared" >&2
  exit 1
fi

exit 0
