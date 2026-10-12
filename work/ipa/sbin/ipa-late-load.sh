#!/bin/sh
# Load the IPA (IP Accelerator) driver AFTER the modem mpss has finished its own init.
#
# Loading IPA *during* early modem init races the modem's own IPA bring-up and silently
# resets the SoC ~13s in (last log every cycle: "ipa 1e40000.ipa: IPA driver setup
# completed"). Loading it *late* -- after the modem's Wireless Data Service is up on qrtr
# -- is safe: the driver logs a benign "unexpected init_completed response" and proceeds,
# creating rmnet_ipa0 so ModemManager can instantiate the modem. See sunfish_modem_bringup.
#
# IPA is the linchpin for the WHOLE modem on sm7150 (mainline has no bam-dmux): no IPA ->
# no rmnet/wwan netdev -> ModemManager finds no net port -> no modem object at all.
set -u
log() { echo "ipa-late-load: $*"; }

# Wait up to 90s for the modem's Wireless Data Service to register on qrtr node 0. If
# qrtr-lookup is missing or never matches, fall through after the timeout (the modem is
# up well before then) -- the trailing settle sleep is the real safety margin.
i=0
while [ "$i" -lt 90 ]; do
	if qrtr-lookup 2>/dev/null | grep -q "Wireless Data Service"; then
		log "Wireless Data Service up after ${i}s"
		break
	fi
	i=$((i + 1))
	sleep 1
done

# Let the modem settle past its own IPA bring-up before loading the AP-side driver.
sleep 8

# -i bypasses the `install ipa /bin/true` directive in modprobe.d (which blocks udev/boot
# autoload). This is the only thing that may load ipa, and only here, post-modem-init.
log "loading ipa"
modprobe -i ipa
