#!/bin/sh
# Cleanly unload IPA before reboot/shutdown.
#
# Rebooting with IPA LOADED hangs the SoC (USB stays enumerated with cdc_ncm TX-timeouts,
# console silent, no recovery because watchdog.open_timeout=0). Tearing the data path down
# first -- stop ModemManager, drop rmnet_ipa0, remove the module -- is runtime-proven to
# leave the device responsive. Wired as the ipa-late-load.service ExecStop so it runs on
# every shutdown/reboot. See sunfish_modem_bringup.
set -u
systemctl stop ModemManager 2>/dev/null || true
ip link set rmnet_ipa0 down 2>/dev/null || true
modprobe -r ipa 2>/dev/null || true
