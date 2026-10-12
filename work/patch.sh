#!/bin/sh
set -e
cd "${WORK:-/home/realni/pixel-a4-linux/mobian/work}"
KVER=7.1.0-sm7150+
# Where /lib/modules comes from. Two ways, pick one:
#   KSRC    -- the kernel build tree that KVER names; modules_install runs against it.
#   MODTREE -- a directory holding an already-installed lib/modules/$KVER (produce it with
#              `make modules_install INSTALL_MOD_PATH=<dir> INSTALL_MOD_STRIP=1`). 35 MB
#              stripped vs an 11 GB build tree, so this is what to ship to a build box that
#              does not have the kernel checked out.
# Either way it is the single source of truth for anything in /lib/modules.
KSRC=${KSRC:-/home/realni/pixel-a4-linux/kernel/linux-fork}
KMAKE="ARCH=arm64 CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}"

# Assert the source really carries KVER. A module built from a different kernel loads as
# "invalid module format" and the subsystem then silently never comes up -- which is exactly
# how the device ended up on a bare rc3 image with no audio/camera/NFC (2026-07-31).
if [ -n "$MODTREE" ]; then
  [ -s "$MODTREE/lib/modules/$KVER/modules.dep" ] || {
    echo "FATAL: MODTREE=$MODTREE has no lib/modules/$KVER/modules.dep" >&2; exit 1; }
else
  KREL=$(make -s -C "$KSRC" $KMAKE kernelrelease 2>/dev/null | tail -1)
  if [ "$KREL" != "$KVER" ]; then
    echo "FATAL: KSRC=$KSRC builds '$KREL' but KVER=$KVER" >&2
    echo "       point KSRC at the matching tree (branch sunfish-venus-v7.2) or fix KVER" >&2
    exit 1
  fi
fi

# Preflight the other build inputs that are NOT committed here (README, "Step 3 — Build the
# image"): the kernel zboot image + dtb, and the hexagonrpcd binary + library. These used to
# be checked where they are consumed -- hexagonrpcd ~400 lines down, the kernel ~660 lines
# down, i.e. AFTER the entire chroot -- so a builder missing one burned the whole build
# before being told. Resolve and validate them up front; the consumers below just use them.
KIMG=${KIMG:-$KSRC/arch/arm64/boot/vmlinuz.efi}
KDTB=${KDTB:-$KSRC/arch/arm64/boot/dts/qcom/sm7150-google-sunfish.dtb}
HEXRPCD=${HEXRPCD:-hexagonrpc/bin/hexagonrpcd}
HEXRPCLIB=${HEXRPCLIB:-hexagonrpc/lib/libhexagonrpc.so.0.4}
# hexagonrpc/ itself is tracked (sensor configs + units); the binaries inside it are not.
# Checked explicitly because the block that consumes it is gated on the directory, and a
# silent skip there costs you every sensor with no error anywhere.
missing=
[ -d hexagonrpc ] || missing="$missing\n  hexagonrpc/ (sensor configs + units, tracked in git)"
for v in KIMG KDTB HEXRPCD HEXRPCLIB; do
  eval "f=\$$v"
  [ -e "$f" ] || missing="$missing\n  $v=$f"
done
# The device/distro blobs consumed further down. They used to fail where they are used --
# qbootctl ~150 lines in, ath10k ~200 -- for the same reason KIMG once did. Same preflight.
for f in qbootctl ld-musl-aarch64.so.1 ath10k-WCN3990-board-2.bin ath10k-WCN3990-firmware-5.bin; do
  [ -e "$f" ] || missing="$missing\n  $f"
done
[ -f userdata-nested.simg ] || missing="$missing\n  userdata-nested.simg (build it with work/build-tools/make-nested-image.sh)"
if [ -n "$missing" ]; then
  printf 'FATAL: build inputs missing (you build these yourself, they are not committed):%b\n' \
    "$missing" >&2
  echo "  KIMG / KDTB       kernel branch sunfish-venus-v7.2. KIMG must be the zboot" >&2
  echo "                    vmlinuz.efi -- an uncompressed Image will NOT boot here." >&2
  echo "  HEXRPCD/HEXRPCLIB github.com/linux-msm/hexagonrpc with docs/hexagonrpc-series/" >&2
  echo "                    applied. Without them no sensor ever comes up." >&2
  echo "  qbootctl + loader pmOS aarch64 (musl) build: usr/bin/qbootctl and" >&2
  echo "                    lib/ld-musl-aarch64.so.1 out of a pmOS sm7150 rootfs." >&2
  echo "  ath10k-WCN3990-*  from linux-firmware; board-2.bin must carry variant=google_sunfish." >&2
  echo "  userdata-nested   the nested-GPT image patch.sh edits; see docs/internals.md." >&2
  exit 1
fi

simg2img userdata-nested.simg nested.img
LOOP=$(losetup --sector-size 4096 -P --show -f nested.img)
echo "loop=$LOOP"
# -P makes the kernel scan the partitions, but it is udev that creates the /dev/loopNpM
# nodes. In a container /dev is a plain tmpfs with no udev, so the partitions exist in
# sysfs and nowhere else. Materialise them from sysfs; a no-op on a normal host.
# Compare against sysfs rather than testing for existence: partition minors come from the
# blkext pool and are NOT reused on the next losetup, so a node left over from an earlier
# run points at a dead device and mount fails with "not a valid block device".
for p in /sys/block/"${LOOP##*/}"/*p[0-9]*; do
  n="/dev/${p##*/}"; mm=$(tr ':' ' ' < "$p/dev")
  [ "$(stat -Lc '%Hr %Lr' "$n" 2>/dev/null)" = "$mm" ] && continue
  rm -f "$n"; mknod "$n" b $mm
done
mkdir -p rmnt emnt
mount "${LOOP}p2" rmnt
RUUID=$(blkid -s UUID -o value "${LOOP}p2"); echo "root UUID=$RUUID"
# The debos build leaves / owned by the build user; systemd-tmpfiles then refuses every
# /tmp rule ("unsafe path transition") -> /tmp/.X11-unix is never created -> kwin can't
# start Xwayland ("Failed to create Xwayland connection sockets") and all X11 apps die.
chown root:root rmnt
install -m0755 hooks/subpartitions rmnt/etc/initramfs-tools/hooks/subpartitions
install -m0755 scripts/subpartitions rmnt/etc/initramfs-tools/scripts/local-top/subpartitions
# watchdog-kick for the booted Mobian (so it doesn't reboot ~50s after boot)
install -Dm755 watchdog-kick rmnt/usr/sbin/watchdog-kick
mkdir -p rmnt/etc/modules-load.d; echo qcom_wdt > rmnt/etc/modules-load.d/qcom_wdt.conf
# Bluetooth input: uhid is needed for BLE-HID (HID-over-GATT / HOG) peripherals -- keyboards,
# mice, gamepads -- otherwise bluetoothd's input-hog profile accept fails and no /dev/input
# node is created even though the device shows "Connected". uinput lets AVRCP create the
# media-key passthrough device for BT headsets; joydev adds legacy /dev/input/js* for pads.
# All three are =m and were NOT autoloaded -> load at boot.
printf 'uhid\nuinput\njoydev\n' > rmnt/etc/modules-load.d/bluetooth-input.conf
# The BT-off crash (turning Bluetooth OFF with a device still connected powers off the
# WCN3990 mid-stream, the BT geni UART runtime-autosuspends, geni_se_resources_off drops its
# interconnect vote while the serial engine still has residual RX state -> NoC timeout ->
# qcom_wdt resets the phone) used to be worked around here by pinning 88c000.serial
# runtime-active. That pin is gone: the ICC half is now fixed properly in the kernel by
# marking the QUP0 BCM keepalive (drivers/interconnect/qcom/sm7150.c), and the pin cost deep
# sleep -- it held gcc_qupv3_wrap0_s3_clk, hence bi_tcxo, up forever even with BT switched off.
mkdir -p rmnt/etc/udev/rules.d
# Second, unrelated problem on the same UART: gpio41 (its RX line) is also wired up as a dedicated wake
# IRQ. TLMM deliberately keeps RAW_STATUS_EN set for edge IRQs while they are masked, so
# every byte of BT traffic latches an edge that nothing ever acks. dev_pm_arm_wake_irq()
# then arms an already-pending IRQ at dpm_suspend_noirq and irq_pm_handle_wakeup() aborts
# the suspend ~1s in, every single time (pm_wakeup_irq reported IRQ 152). Arming is gated
# on device_may_wakeup(), so clearing this is enough. Costs BT wake-from-suspend, which
# has never worked on this port anyway.
printf 'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="88c000.serial", ATTR{power/wakeup}="disabled"\n' > rmnt/etc/udev/rules.d/90-bt-geni-no-autosuspend.rules
# WCD9375 audio fix: the SoundWire paths program their data ports at stream
# prepare using no-PM register transfers, which -EIO unless the SWR bus clock
# (from the rx/tx macro, gated by the SoundWire controller's iface clock) is
# already running. Keeping the SoundWire controllers + macros runtime-active
# keeps that clock up, so the Headphones sink (RX: 62ef + rx-macro 62ee +
# va-macro 62f2) and the WCD9375 headset-mic path (TX: 62ed + tx-macro 62ec)
# prepare instead of the card dropping to profile "off".
# (Root-caused 2026-07-24; see WCD9375 memory.)
{
  printf 'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="62ee0000.codec", ATTR{power/control}="on"\n'
  printf 'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="62f20000.codec", ATTR{power/control}="on"\n'
  printf 'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="62ef0000.soundwire", ATTR{power/control}="on"\n'
  printf 'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="62ec0000.codec", ATTR{power/control}="on"\n'
  printf 'ACTION=="add", SUBSYSTEM=="platform", KERNEL=="62ed0000.soundwire", ATTR{power/control}="on"\n'
} > rmnt/etc/udev/rules.d/90-sunfish-audio-swr.rules
# ADSP Sensor Core -> iio-sensor-proxy. sunfish's sensors (LSM6DSR accel/gyro, TCS3701
# ALS+prox, LIS2MDL mag) hang off the hypervisor-fenced SSC bus owned by the ADSP, so
# userspace reads them over QMI/QRTR service 400 with libssc, not via IIO drivers.
# iio-sensor-proxy 3.9 ships drv-ssc-{accel,light,proximity} but its stock rules only
# tag light+compass on fastrpc-adsp; sunfish also serves accel and proximity. Append with
# `+=` rather than reassigning the whole list with `=`: an `=` only wins because 81 sorts
# after the stock 80- file, so it would silently regress if the package ever renumbered
# its rules. sunfish has no fused compass, but leaving the stock ssc-compass tag in place
# is harmless — that driver's discover() fails fast and the sensor is simply not offered.
printf 'ACTION=="add", SUBSYSTEM=="misc", KERNEL=="fastrpc-adsp*", ENV{IIO_SENSOR_PROXY_TYPE}+="ssc-accel ssc-proximity"\n' \
  > rmnt/etc/udev/rules.d/81-iio-sensor-proxy-sunfish.rules
# IPA is NOT optional for the modem, and it must be up BEFORE the MPSS boots: Google's
# firmware asserts if the AP-side IPA QMI service is absent when it initialises
# (ipa_hwp_init.c: ipa_hwp_init_rsp_timer_cb: didnt rx any ind frm HWP) and then sits
# hollow -- PIL succeeds, no RF. Same for the servreg locator: qcom_pd_mapper is the sole
# one here (userspace pd-mapper is a no-op) and the modem registers its PDs against it
# during boot. Order both ahead of the remoteproc that boots the MPSS.
# This replaces the old `blacklist ipa` -- that dated from the early-init SoC reset, which
# was really the rpmhpd sync_state clamp and is fixed elsewhere.
mkdir -p rmnt/etc/modprobe.d
printf 'softdep qcom_q6v5_pas pre: ipa qcom_pd_mapper\n' > rmnt/etc/modprobe.d/ipa-first.conf
rm -f rmnt/etc/modprobe.d/blacklist-ipa.conf
# venus: decode is fine to autoload, but the encoder's CVP path silently hard-resets the SoC
# at STREAMON (the dsp_ifaceq patch got S_FMT working, real CVP on the CDSP is still missing).
# venus-enc registering an encoder node is enough for a media app to pick it and reset the
# phone, so keep the module off. Blacklist only -- venus-dec/venus-core still autoload.
printf 'blacklist venus_enc\n' > rmnt/etc/modprobe.d/sunfish-venus.conf
# A/B slot persistence: mark the current boot slot successful at every boot, else the
# bootloader falls back to the other slot after ~7 reboots and soft-bricks the device.
# qbootctl here is the pmOS aarch64 build (musl). musl's loader path (/lib/ld-musl-*)
# does NOT collide with glibc's (/lib/ld-linux-*), so we bundle the musl runtime
# side-by-side and run the unmodified binary on Debian.
install -Dm755 qbootctl rmnt/usr/sbin/qbootctl
install -Dm755 ld-musl-aarch64.so.1 rmnt/lib/ld-musl-aarch64.so.1
ln -sf ld-musl-aarch64.so.1 rmnt/lib/libc.musl-aarch64.so.1
install -Dm644 /dev/stdin rmnt/usr/lib/systemd/system/qbootctl-mark.service <<'UNIT'
[Unit]
Description=Mark current Android A/B boot slot successful
After=local-fs.target
[Service]
Type=oneshot
ExecStart=/usr/sbin/qbootctl -m
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
mkdir -p rmnt/etc/systemd/system/multi-user.target.wants
ln -sf /usr/lib/systemd/system/qbootctl-mark.service rmnt/etc/systemd/system/multi-user.target.wants/qbootctl-mark.service
# --- U-Boot dual-boot: slotflip (the init= target of slotflip*.efi) + slotattrs (a
# read-only GPT slot-attribute dumper for debugging). The three UKIs built on the ESP
# below bake init=/usr/local/sbin/slotflip into their cmdline, so if this file is missing
# the kernel panics with no init -- exactly the regression this preserves. slotflip flips
# the A/B slot and reboots so stock ABL boots the other slot; at runtime it reaches
# /sbin/qbootctl (installed just above).
[ -f scripts/slotflip ] || { echo "FATAL: scripts/slotflip missing (fetch from device: ssh mobian@172.16.42.1 'cat /usr/local/sbin/slotflip')" >&2; exit 1; }
install -Dm755 scripts/slotflip  rmnt/usr/local/sbin/slotflip
install -Dm755 scripts/slotattrs rmnt/usr/local/sbin/slotattrs
sh -n rmnt/usr/local/sbin/slotflip
# Grow the root fs to fill userdata on first boot. The image ships a ~4.1G ext4 inside a
# ~109G offset loop (loop0, created by the subpartitions initramfs hook); without this it
# stays 4.1G and fills up the moment the full app set is installed (which silently breaks
# maliit/presage -> no keyboard, etc). resize2fs is online + idempotent; the flag makes it
# a one-shot.
install -Dm644 /dev/stdin rmnt/usr/lib/systemd/system/resize-root.service <<'UNIT'
[Unit]
Description=Grow root filesystem to fill the userdata partition (first boot)
DefaultDependencies=no
After=local-fs.target
ConditionPathExists=!/var/lib/.rootfs-resized
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'resize2fs "$(findmnt -no SOURCE /)" && touch /var/lib/.rootfs-resized'
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
ln -sf /usr/lib/systemd/system/resize-root.service rmnt/etc/systemd/system/multi-user.target.wants/resize-root.service
# ath10k WCN3990 runtime firmware (passive — only used once ath10k_snoc loads, after the
# mpss modem rproc is up). board-2.bin carries variant=google_sunfish; firmware-5.bin is the
# 60-byte QCA-ATH10K API header (real WLAN fw = wlanmdsp.mbn, already in /lib/firmware/qcom).
install -Dm644 ath10k-WCN3990-board-2.bin    rmnt/usr/lib/firmware/ath10k/WCN3990/hw1.0/board-2.bin
install -Dm644 ath10k-WCN3990-firmware-5.bin rmnt/usr/lib/firmware/ath10k/WCN3990/hw1.0/firmware-5.bin
# Mobian watchdog: let systemd PID1 own /dev/watchdog from the very start (no gap after switch_root).
mkdir -p rmnt/etc/systemd/system.conf.d
printf "[Manager]\nRuntimeWatchdogSec=0\nRebootWatchdogSec=off\n" > rmnt/etc/systemd/system.conf.d/watchdog.conf
# (drop the late OpenRC-style watchdog-kick service so it doesn't fight systemd for the device)
rm -f rmnt/etc/systemd/system/sysinit.target.wants/watchdog-kick.service rmnt/usr/lib/systemd/system/watchdog-kick.service
# fstab root -> UUID (offset loop has no PARTLABEL); match the / entry's device field
sed -i "s#^[^[:space:]#]\+\([[:space:]]\+/[[:space:]]\)#UUID=$RUUID\1#" rmnt/etc/fstab
echo "fstab: $(grep -E '[[:space:]]/[[:space:]]' rmnt/etc/fstab)"
for d in proc sys dev dev/pts; do mount --bind "/$d" "rmnt/$d"; done

echo "chroot-arch=$(chroot rmnt /bin/sh -c 'uname -m')"

# --- SSH access for autonomous host-driven work over USB-net (172.16.42.1) ---
# Install openssh-server in the qemu-binfmt aarch64 chroot. Needs DNS for apt, so
# swap in the host resolv.conf for the duration and restore the image's after.
RESOLV_LINK=
[ -L rmnt/etc/resolv.conf ] && RESOLV_LINK=$(readlink rmnt/etc/resolv.conf)
rm -f rmnt/etc/resolv.conf; cp /etc/resolv.conf rmnt/etc/resolv.conf
chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive sh -ec '
  apt-get update
  apt-get install -y --no-install-recommends openssh-server
  ssh-keygen -A                 # generate host keys (postinst may skip under qemu)
  systemctl enable ssh
  # ...then thrown away again, see the ssh_host_* removal after the chroot. The
  # keygen above stays because the openssh-server postinst is unreliable under qemu
  # and a half-configured package is worse than a wasted keygen.
  # NB: no apostrophes in this block - it is inside sh -ec %s, and one would close it.
  # qcom modem/WiFi/BT userspace: qrtr-ns + rmtfs (bring libqrtr1 too, needed by
  # the prebuilt tqftpserv/pd-mapper). Their services are enabled by the packages.
  apt-get install -y --no-install-recommends qrtr-tools rmtfs
  # iproute2: minbase rootfs lacks `ip`; needed by the USB-net default-route dispatcher.
  apt-get install -y --no-install-recommends iproute2
  # Sensors: trixie ships iio-sensor-proxy 3.7 which has no Sensor Core support at all.
  # forky ships 3.9, which build-deps libssc-dev on arm64 and so can talk to the ADSP
  # SSC over QMI/QRTR (see the 81-iio-sensor-proxy-sunfish udev rule above). libssc-bin
  # brings `ssccli`, the standalone reader used to verify a sensor without the daemon.
  # The forky list+pin are written idempotently here because the Plasma block below
  # (which also writes them) only runs on an sddm image, and sensors are DE-agnostic.
  printf "deb http://deb.debian.org/debian forky main\n" > /etc/apt/sources.list.d/forky.list
  printf "Package: *\nPin: release n=forky\nPin-Priority: 100\n" > /etc/apt/preferences.d/99-forky-low
  apt-get update
  apt-get install -y -t forky iio-sensor-proxy libssc-bin
  # NFC: neard is the only NFC daemon in Debian and it needs libnl >= 3.11, which trixie
  # does not have (3.7.0-2). libnl-route-3-200 MUST be listed explicitly: pulling only
  # neard makes apt satisfy the libnl-3/libnl-genl bump while leaving libnl-route behind,
  # and its solution to that is to REMOVE wpasupplicant -- i.e. it silently trades WiFi
  # for NFC. Naming all three keeps it to an in-place upgrade of one soname family
  # (libnl-3.so.200 and friends are unchanged) with nothing removed.
  apt-get install -y -t forky neard libnl-3-200 libnl-genl-3-200 libnl-route-3-200
  # Plasma DE (installed by the debos recipe built with `-e plasma`): make SDDM the
  # display manager in place of Phosh, and add the two recommends-free omissions:
  #   - pkexec: separate package in Debian 13, needed by the Switch Mode launcher
  #   - kirigami-addons formcard QML module: without it the Plasma Mobile first-run
  #     wizard pages (wifi/cellular/time) render BLANK.
  # Guarded on sddm being present so this is a no-op on a Phosh base image.
  if command -v sddm >/dev/null 2>&1; then
    apt-get install -y --no-install-recommends pkexec qml6-module-org-kde-kirigamiaddons-formcard
    # --- Plasma 6.6.5 from Debian forky (trixie ships only 6.3.6) ---
    # Partial dist-upgrade toward testing: pin forky LOW (100 < trixie 500) so only the
    # explicitly `-t forky` packages + the deps they force pull from forky; the Plasma
    # stack then upgrades to 6.6.5 (Qt 6.10). ~473 pkgs incl glibc 2.42; systemd/udev/
    # dbus/NM/pipewire/ModemManager stay trixie (hw bringup unaffected). --force-confold
    # preserves our DE configs (SDDM autologin, mode-toggle, BT-geni udev).
    # NB double quotes: this whole block is the body of `sh -ec '...'`, so a single quote
    # here silently CLOSES that string. Until this was fixed the chroot received a script
    # truncated at this line (unterminated `if` -> sh exits 2 -> set -e aborts patch.sh),
    # so nothing in the block ran at all. `bash -n` does not catch it: quote parity is even.
    printf "deb http://deb.debian.org/debian forky main\n" > /etc/apt/sources.list.d/forky.list
    printf "Package: *\nPin: release n=forky\nPin-Priority: 100\n" > /etc/apt/preferences.d/99-forky-low
    apt-get update
    # plasma-nm/nano/pa MUST be on the same major as plasma-mobile. The mobile shell 6.7
    # imports org.kde.plasma.networkmanagement.cellular (via SignalStrengthInfo, pulled in by
    # every MobileShell status type), and that QML module ships ONLY in plasma-nm 6.7 -- it is
    # absent from trixie 6.3.4. Installing just plasma-mobile from forky leaves these three at
    # trixie, so the whole MobileShell QML chain fails to resolve: the mobile LockScreen.qml
    # falls back to the generic desktop locker (an ugly greeter) and the homescreen renders
    # black. plasma-nano is the mobile shell base package, plasma-pa its audio applet, so pin
    # all three to forky alongside plasma-mobile. (Diagnosed 2026-08-01 on a fresh build.)
    # NOTE: no apostrophes in this block -- it runs inside a single-quoted sh -c string.
    apt-get install -y -t forky -o Dpkg::Options::=--force-confold \
      plasma-workspace plasma-desktop plasma-mobile plasma-nm plasma-nano plasma-pa
    # Same skew class as the three above, one layer down: libcamera-ipa MUST match the
    # libcamera runtime. camss on SM7150 is RDI-only (raw Bayer, no hardware demosaic), so
    # libcamera does the debayer in software via ipa_soft_simple -- and it version-checks IPA
    # modules and refuses a mismatched one. Left at trixie 0.4.0 beside libcamera0.7 there is
    # no loadable IPA, hence no soft ISP: the stream can only be offered as SRGGB10_CSI2P, the
    # requested size gets adjusted, configure() returns EINVAL and every camera app dies with
    # "The configuration is not valid". Note -t forky does NOT prevent this by itself -- it is
    # a preference, and apt still takes a dependency from trixie when that also satisfies it,
    # which is exactly how libcamera-dev 0.7.2 and libcamera-ipa 0.4.0 landed side by side.
    # gstreamer1.0-libcamera skews identically and breaks gstreamer camera pipelines.
    # (Diagnosed 2026-08-01 on the live device; symptom was a camera app that never previewed.)
    # NOTE: no apostrophes in this block -- it runs inside a single-quoted sh -c string.
    apt-get install -y -t forky -o Dpkg::Options::=--force-confold \
      libcamera-ipa gstreamer1.0-libcamera
    # feedbackd drives the Plasma MOBILE SHELL haptics (lock-screen keyboard +
    # quicksettings: HapticsEffect.buttonVibrate -> org.sigxcpu.Feedback.Haptic ->
    # drv2624). Separate path from the maliit/hfd keyboard haptics above. The forky
    # upgrade can drop it, so (re)install explicitly; its theme is shipped below.
    apt-get install -y feedbackd
    # The partial upgrade can reset the dbus setuid launch-helper group to polkitd,
    # which silently breaks EVERY KAuth system-bus helper (flashlight, backlight/
    # brightness, ...) because the messagebus user can no longer exec it. Restore the
    # known-good owner/mode.
    H=/usr/lib/dbus-1.0/dbus-daemon-launch-helper
    [ -e "$H" ] && { chgrp messagebus "$H"; chmod 4754 "$H"; }
    systemctl disable phosh.service 2>/dev/null || true
    echo /usr/bin/sddm > /etc/X11/default-display-manager
    systemctl enable sddm.service
    systemctl set-default graphical.target
  fi
'
rm -f rmnt/etc/resolv.conf
[ -n "$RESOLV_LINK" ] && ln -s "$RESOLV_LINK" rmnt/etc/resolv.conf
# --- per-device SSH host keys ---
# The keys generated in the chroot above are baked into the image, so every phone
# flashed from it shares one host identity. Anyone with the published image holds
# the private keys of every device running it, and the known_hosts mismatch that
# would normally flag an impersonated host never fires. This repo is public, so the
# image is too. Strip them and regenerate on first boot instead.
#
# `ssh-keygen -A` only creates key types that are MISSING, so the ExecStartPre is a
# no-op on every later boot - no key churn, no changing fingerprints. It runs as an
# ExecStartPre of ssh.service rather than a standalone unit so it cannot lose an
# ordering race against sshd: sshd will not start until it has returned.
#
# vvv 2026-08-28: the first cut of this shipped a headless image. vvv
# A drop-in APPENDS to ExecStartPre, and the shipped unit already has
# `ExecStartPre=/usr/sbin/sshd -t`. So the resolved order was `sshd -t` THEN keygen,
# and `sshd -t` itself dies with "no hostkeys available -- exiting" when the keys are
# absent -- which is exactly the state we just created. ExecStartPre failed, the unit
# hit its start limit after 5 tries, and sshd never ran on ANY fresh flash. The empty
# `ExecStartPre=` resets the inherited list so we can put the keygen FIRST and then
# re-add the config test. Verified on-device by deleting every host key and
# restarting: 3 keys regenerated, unit active, listening on :22.
rm -f rmnt/etc/ssh/ssh_host_*
install -d rmnt/etc/systemd/system/ssh.service.d
printf '[Service]\nExecStartPre=\nExecStartPre=/usr/bin/ssh-keygen -A\nExecStartPre=/usr/sbin/sshd -t\n' \
  > rmnt/etc/systemd/system/ssh.service.d/regenerate-host-keys.conf
# host pubkey -> mobian (uid 1000) authorized_keys; passwordless sudo for non-interactive ops
if [ -f ssh-authorized-keys ]; then
  install -d -m700 rmnt/home/mobian/.ssh
  install -m600 ssh-authorized-keys rmnt/home/mobian/.ssh/authorized_keys
  chown -R 1000:1000 rmnt/home/mobian/.ssh
  printf 'mobian ALL=(ALL) NOPASSWD:ALL\n' > rmnt/etc/sudoers.d/90-mobian-nopasswd
  chmod 440 rmnt/etc/sudoers.d/90-mobian-nopasswd
fi

# --- USB-net uplink for headless apt-over-USB ---
# NetworkManager's built-in USB-gadget support regenerates a gateway-less usb0 connection
# (172.16.42.1/24) on every gadget (re)enumeration, so the device has no default route at
# boot. This NM dispatcher re-asserts a LOW-priority default route (+DNS) via the host
# (172.16.42.2) on each usb0 'up' using `ip route replace` (idempotent, no NM reentrancy).
# metric 900 keeps wifi/cellular preferred whenever they are present. Needs iproute2 (above).
if [ -d usbnet ]; then
  install -Dm755 usbnet/90-usb0-uplink rmnt/etc/NetworkManager/dispatcher.d/90-usb0-uplink
fi

# --- rmtfs must serve the modem's EFS READ-WRITE ---
# Debian's rmtfs.service ships `rmtfs -r -P -s`, and upstream documents -r as "avoid writing
# to storage": storage_pread/pwrite then operate on an in-RAM shadow buffer and storage_sync()
# is a no-op, so every EFS write the modem makes is thrown away at reboot. That is why no
# MCFG/PDC selection ever survived a boot here. Android's rmt_storage is read-write. Drop -r.
# Not sunfish-specific: this affects any Debian install on a Qualcomm phone using the packaged
# unit (rmtfs 1.1-4). Back up modemst1/modemst2/fsg/fsc before first boot with this enabled.
install -d rmnt/etc/systemd/system/rmtfs.service.d
printf '[Service]\nExecStart=\nExecStart=/usr/bin/rmtfs -P -s\n' \
  > rmnt/etc/systemd/system/rmtfs.service.d/rw.conf

# --- WCN3990 WiFi + Bluetooth bringup (qcom mainline userspace, replicating pmOS) ---
# qrtr-ns + rmtfs come from apt above; tqftpserv + pd-mapper are prebuilt (built on-device
# against Debian libs: tqftpserv->libqrtr+libzstd, pd-mapper->libqrtr+liblzma).
if [ -d wcn ]; then
  # wcn/bin/ is gitignored (locally built), so a clean checkout has neither binary. Debian
  # packages both -- `tqftpserv` and `protection-domain-mapper` -- so fall back to those and
  # symlink them under the /usr/local/bin path the units name. A prebuilt wcn/bin/tqftpserv
  # still wins: ours is patched to also serve the mcfg /readonly/vendor/mbn/ tree.
  if [ -x wcn/bin/tqftpserv ] && [ -x wcn/bin/pd-mapper ]; then
    install -Dm755 wcn/bin/tqftpserv  rmnt/usr/local/bin/tqftpserv
    install -Dm755 wcn/bin/pd-mapper  rmnt/usr/local/bin/pd-mapper
  else
    echo "wcn/bin not present -> installing tqftpserv + protection-domain-mapper from Debian"
    chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive \
      apt-get install -y --no-install-recommends tqftpserv protection-domain-mapper
    mkdir -p rmnt/usr/local/bin
    for b in tqftpserv pd-mapper; do
      t=$(chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/sh -c "command -v $b" 2>/dev/null)
      [ -n "$t" ] || { echo "FATAL: $b not found in the image after apt install" >&2; exit 1; }
      ln -sf "$t" "rmnt/usr/local/bin/$b"
    done
  fi
  install -Dm755 wcn/sbin/wcn-wifi-bringup.sh rmnt/usr/local/sbin/wcn-wifi-bringup.sh
  install -Dm755 wcn/sbin/wcn-bt-addr.sh      rmnt/usr/local/sbin/wcn-bt-addr.sh
  for u in tqftpserv pd-mapper wcn-wifi wcn-bt; do
    install -Dm644 "wcn/units/$u.service" "rmnt/etc/systemd/system/$u.service"
    ln -sf "/etc/systemd/system/$u.service" \
      "rmnt/etc/systemd/system/multi-user.target.wants/$u.service"
  done
  # ath10k_snoc must probe ONCE, after WLFW is up (else "host capability rejected: 90")
  echo 'blacklist ath10k_snoc' > rmnt/etc/modprobe.d/ath10k-snoc-blacklist.conf
  # ath10k has no MAC in DT or firmware and falls back to eth_random_addr(), so the
  # WiFi address - and its DHCP lease - changed on every boot. Set WIFI_MAC to THIS
  # handset's own WiFi address to pin it (from the stock bugreport:
  # `grep wifi_sta_factory_mac_address`). Deliberately opt-in and not hardcoded: this
  # repo is public, and baking one device's MAC in would give every phone flashed
  # from the image the same address. Unset = unchanged behaviour (random each boot).
  # Verified 2026-08-15 on sunfish across cold boots: same MAC, same DHCP lease.
  if [ -n "${WIFI_MAC:-}" ]; then
    sed "s/@WIFI_MAC@/$WIFI_MAC/" wcn/network/10-wld0-mac.link.in \
      > rmnt/etc/systemd/network/10-wld0-mac.link
    chmod 644 rmnt/etc/systemd/network/10-wld0-mac.link
    echo "wifi MAC pinned to $WIFI_MAC"
  else
    echo "WIFI_MAC unset: WiFi MAC stays random per boot (see wcn/network/10-wld0-mac.link.in)"
  fi
  # pd-mapper + fw loads need the device firmware dir on the search path
  echo 'w /sys/module/firmware_class/parameters/path - - - - /lib/firmware/qcom/sm7150/google/sunfish' \
    > rmnt/etc/tmpfiles.d/qcom-fw-path.conf
fi
# --- IPA modem data path. ipa itself now loads early via the softdep above; what is left
# here is the rmnet_ipa0 / ModemManager re-probe after modem init, and the clean teardown on
# shutdown (rebooting with it loaded hangs the SoC). The load in ipa-late-load.sh is a no-op
# once the softdep has already brought it in. cmdline module_blacklist=ipa is stripped in the
# ESP step below.
# NOTE: ipa/ is a build input that is NOT committed here, so on a clean checkout this whole
# block is skipped and the softdep above is the only thing ordering IPA -- which is the part
# that actually matters. The dev device still has ipa-late-load.service enabled from an older
# build; that is drift, not a requirement.
if [ -d ipa ]; then
  install -Dm755 ipa/sbin/ipa-late-load.sh rmnt/usr/local/sbin/ipa-late-load.sh
  install -Dm755 ipa/sbin/ipa-teardown.sh  rmnt/usr/local/sbin/ipa-teardown.sh
  install -Dm644 ipa/units/ipa-late-load.service rmnt/etc/systemd/system/ipa-late-load.service
  ln -sf /etc/systemd/system/ipa-late-load.service \
    rmnt/etc/systemd/system/multi-user.target.wants/ipa-late-load.service
fi
# --- NFC: keep the adapter polling. The ST54J binds via nxp-nci_i2c (kernel commits
# d47a99447bad + 6546445451c6; the DT enable-gpios rename is ff0004e857d9), and neard
# comes from apt above, but neard itself never polls on its own: StartPollLoop has to be
# called by a D-Bus client, and neard drops the loop again after each target it activates.
# Plasma Mobile ships no NFC client at all, so without this unit the hardware is bound,
# powered and completely inert -- tapping a tag does nothing.
#
# This does cost battery: an armed poll loop pulses the RF field continuously. It is not
# gated on screen state, because the only cheap signal available (backlight brightness)
# was not verified to track blanking on this panel, and a wrong guess there would mean
# NFC silently never polls. `systemctl disable --now nfc-poll` if the drain matters more.
install -Dm755 /dev/stdin rmnt/usr/local/bin/nfc-poll <<'EOF'
#!/bin/sh
A=/org/neard/nfc0
while :; do
  if [ "$(busctl --system get-property org.neard $A org.neard.Adapter Polling 2>/dev/null)" \
       != "b true" ]; then
    busctl --system set-property org.neard $A org.neard.Adapter Powered b true 2>/dev/null
    busctl --system call org.neard $A org.neard.Adapter StartPollLoop s Initiator \
      >/dev/null 2>&1
  fi
  sleep 2
done
EOF
install -Dm644 /dev/stdin rmnt/etc/systemd/system/nfc-poll.service <<'EOF'
[Unit]
Description=Keep the NFC adapter polling for tags
Requires=neard.service
After=neard.service

[Service]
ExecStart=/usr/local/bin/nfc-poll
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/nfc-poll.service \
  rmnt/etc/systemd/system/multi-user.target.wants/nfc-poll.service
# --- Idle power: backstop that binds venus so rpmhpd/interconnect sync_state() can fire.
# venus_core + venus_dec autoload from the DT now (only venus_enc stays blacklisted, see
# venus-blacklist.conf), so this is normally a no-op. It stays as a backstop because if nothing
# binds aa00000.video-codec it is the last unbound consumer of rpmhpd + the config/mmss/gem
# NoCs, and that regresses idle power silently. While a provider has an unbound
# consumer, sync_state() never runs: rpmhpd_aggregate_corner() then pins EVERY rail to its
# maximum corner in the RPMh SLEEP set as well as the active set, and the NoCs keep the
# boot-time INT_MAX bandwidth clamp. Measured effect of loading it: state_synced 0 -> 1, every
# INT_MAX gone, cx/mx down to corner 64, and DDR DVFS starts actually switching frequency
# (was count:1 on two frequencies for a whole boot). Still ordered after sshd so that on a kernel
# where autoload is broken the modprobe here cannot wedge the boot before the phone is reachable.
{
  printf '[Unit]\n'
  printf 'Description=Bind venus so rpmhpd/interconnect sync_state() can fire\n'
  printf 'After=systemd-user-sessions.service sshd.service\n'
  printf '[Service]\n'
  printf 'Type=oneshot\n'
  printf 'RemainAfterExit=yes\n'
  printf 'ExecStart=/sbin/modprobe venus_dec\n'
  printf '[Install]\n'
  printf 'WantedBy=multi-user.target\n'
} > rmnt/etc/systemd/system/venus-rpmhpd-sync.service
ln -sf /etc/systemd/system/venus-rpmhpd-sync.service \
  rmnt/etc/systemd/system/multi-user.target.wants/venus-rpmhpd-sync.service
# --- hexagonrpcd sensor daemons: serve the ADSP root PD + sensors PD FastRPC endpoints so the
# SEE/CHRE sensor firmware brings up (replaces the old stop-adsp-ssr workaround, now that the
# sar.cc:27 SSR loop is fixed at the source via the smp2p sleepstate dtb entry added below).
if [ -d hexagonrpc ]; then
  # HEXRPCD / HEXRPCLIB resolved and validated by the preflight at the top of this script.
  install -Dm755 "$HEXRPCD" rmnt/usr/bin/hexagonrpcd
  install -Dm644 "$HEXRPCLIB" rmnt/usr/lib/aarch64-linux-gnu/libhexagonrpc.so.0.4
  # NOTE: sensors/config/s5_lsm6dsr.json deliberately DIFFERS from the stock capture.
  # Its .orient block is x=+y y=-x z=+z, i.e. stock's -y/+x/+z plus 180 deg about Z.
  # Without that half-turn iio-sensor-proxy reports "bottom-up" while the phone is
  # upright, so KWin auto-rotates to Rotation 2 instead of 8 and the screen sits
  # upside down. ACCEL_MOUNT_MATRIX in udev does NOT help: the ssc-accel backend
  # ignores it and takes the matrix from the ADSP (which returns all zeros).
  # Do not "restore" this file from a fresh vendor capture without re-applying it.
  mkdir -p rmnt/usr/share/qcom/sm7150/Google && cp -a hexagonrpc/share/sunfish rmnt/usr/share/qcom/sm7150/Google/
  install -Dm644 hexagonrpc/units/hexagonrpcd-adsp-rootpd.service rmnt/etc/systemd/system/hexagonrpcd-adsp-rootpd.service
  install -Dm644 hexagonrpc/units/hexagonrpcd-adsp-sensorspd.service rmnt/etc/systemd/system/hexagonrpcd-adsp-sensorspd.service
  ln -sf /etc/systemd/system/hexagonrpcd-adsp-rootpd.service \
    rmnt/etc/systemd/system/multi-user.target.wants/hexagonrpcd-adsp-rootpd.service
  ln -sf /etc/systemd/system/hexagonrpcd-adsp-sensorspd.service \
    rmnt/etc/systemd/system/multi-user.target.wants/hexagonrpcd-adsp-sensorspd.service
fi
# --- sensor start ORDER (2026-07-31). iio-sensor-proxy probes its backends exactly ONCE at
# startup and never rescans. The ssc-accel backend needs hexagonrpcd to already be serving the
# ADSP sensor registry, which cannot happen until the ADSP remoteproc is up (~32 s). If the
# proxy probes before that it caches HasAccelerometer=false for the WHOLE boot -> KWin never
# claims the accelerometer -> no auto-rotation. ALS/proximity frequently still succeed, so the
# split (light yes, accel no) is the fingerprint of this race, and it looks per-boot flaky.
# ★ Do NOT "fix" this by polling HasAccelerometer from a gate: the gdbus query itself
# D-Bus-activates the proxy and poisons it. Order it, don't poll it.
install -Dm644 /dev/stdin rmnt/etc/systemd/system/iio-sensor-proxy.service.d/10-after-hexagonrpcd.conf <<'UNIT'
[Unit]
Wants=hexagonrpcd-adsp-sensorspd.service
After=hexagonrpcd-adsp-sensorspd.service hexagonrpcd-adsp-rootpd.service

[Service]
ExecStartPre=/bin/sh -c 'n=0; while [ "$(systemctl is-active hexagonrpcd-adsp-sensorspd)" != active ]; do n=$((n+1)); [ $n -ge 120 ] && break; sleep 0.5; done; sleep 4'
UNIT
# Hold the graphical session until the accelerometer is actually present, so KWin's one-shot
# probe at session start sees it. Bounded and non-fatal on purpose: a sensor fault must never
# block login (break, not exit 1).
install -Dm644 /dev/stdin rmnt/etc/systemd/system/sddm.service.d/10-wait-for-sensors.conf <<'UNIT'
[Unit]
Wants=hexagonrpcd-adsp-sensorspd.service
After=hexagonrpcd-adsp-sensorspd.service

[Service]
ExecStartPre=/bin/sh -c 'n=0; until [ "$(gdbus call --system -d net.hadess.SensorProxy -o /net/hadess/SensorProxy -m org.freedesktop.DBus.Properties.Get net.hadess.SensorProxy HasAccelerometer 2>/dev/null)" = "(<true>,)" ]; do n=$((n+1)); [ $n -ge 75 ] && break; sleep 1; done'
UNIT
# --- kernel modules: install the WHOLE tree straight from the kernel build.
# This used to overlay ~16 individual .ko into the base image's module dir. That was a
# permanent vermagic hazard (an rc3-built .ko in a v7.2 tree loads as "invalid module format"
# and the subsystem then silently never comes up) and the list had drifted out of sync with
# both the kernel config and the asset tree: it asked for 16 modules where only 5 were
# present, including smp2p_sleepstate.ko, which cannot exist at all while
# CONFIG_QCOM_SMP2P_SLEEPSTATE is unset. v7.2 builds every driver we rely on itself -- camss,
# imx355/imx363, v4l2-cci, slg51000, cs35l41, fastrpc, soundwire-qcom, i2c-qcom-cci, the
# q6/TDM audio stack, qcom-wdt -- so install the lot and let depmod sort it out. The
# per-driver rationale now lives in the kernel commits on branch sunfish-venus-v7.2.
# NOTE INSTALL_MOD_PATH must be absolute. rmnt/lib is a merged-/usr symlink to usr/lib and
# mkdir -p follows it, so modules land in rmnt/usr/lib/modules as intended -- see
# work/RESCUE-INITRAMFS-SSH.md for what happens when a lib/ path replaces that symlink.
# NOTE INSTALL_MOD_STRIP=1 needs the cross strip; the host x86 strip cannot read aarch64
# modules and modules_install dies on the first one.
if [ -n "$MODTREE" ]; then
  # modules.dep in a staged tree was already generated by depmod against that same tree and
  # its paths are relative to /lib/modules/$KVER, so it is valid as-is -- no re-depmod.
  mkdir -p rmnt/usr/lib/modules
  cp -a "$MODTREE/lib/modules/$KVER" rmnt/usr/lib/modules/
else
  make -C "$KSRC" modules_install $KMAKE INSTALL_MOD_PATH="$PWD/rmnt" INSTALL_MOD_STRIP=1
fi
[ -s "rmnt/lib/modules/$KVER/modules.dep" ] || {
  echo "FATAL: no modules.dep for $KVER in the image" >&2; exit 1; }
echo "modules installed: $(find "rmnt/lib/modules/$KVER" -name '*.ko*' | wc -l) for $KVER"
# qcom-wdt is listed in modules-load.d, i.e. it is loaded from the INITRAMFS -- the
# update-initramfs further down is what actually makes a change to it take effect, not the
# copy into /lib/modules. Everything else autoloads from the DT.

# --- sunfish audio userspace: saved mixer state (SEC_TDM_RX_0 routing + moderate amp
# volumes), the UCM2 profile, the S16 sink override, and the CS35L41 CSPL firmware.
if [ -d kernel ]; then
  install -Dm644 kernel/asound.state rmnt/var/lib/alsa/asound.state
  # UCM2 profile: PipeWire/WirePlumber pick up the card as a desktop sink
  # ("Internal stereo speakers"); hw volumes fixed safe, softvol on top.
  install -Dm644 "kernel/ucm/Google/sunfish/HiFi.conf" \
    rmnt/usr/share/alsa/ucm2/Google/sunfish/HiFi.conf
  install -Dm644 "kernel/ucm/conf.d/sm8250/google-GooglePixel4a.conf" \
    rmnt/usr/share/alsa/ucm2/conf.d/sm8250/google-GooglePixel4a.conf
  install -Dm644 "kernel/ucm/conf.d/sm8250/Google Pixel 4a.conf" \
    "rmnt/usr/share/alsa/ucm2/conf.d/sm8250/Google Pixel 4a.conf"
  # Force the sink to S16 (the sec-TDM link runs 16-bit slots; a 24-bit
  # PipeWire stream is accepted by the DSP but comes out inaudible).
  install -Dm644 kernel/wireplumber/51-sunfish-s16.conf \
    rmnt/etc/wireplumber/wireplumber.conf.d/51-sunfish-s16.conf
  # CS35L41 CSPL speaker-protection DSP firmware (stock vendor blobs) —
  # UCM preloads it and routes PCM through the DSP; unlocks stock gain 17.
  # The -google-sunfish-{ear,spk} set gives each amp its own tuning
  # (DT cirrus,subsystem-id + sound-name-prefix); plain pair = fallback.
  for f in kernel/cirrus/*; do
    install -Dm644 "$f" "rmnt/lib/firmware/cirrus/${f##*/}"
  done
fi
# --- MCFG modem carrier-config RFS tree, extracted from the stock vendor partition
# (super -> vendor_a -> rfs/msm/mpss/readonly). The patched tqftpserv above (wcn/bin/tqftpserv,
# which adds a /readonly/vendor/mbn/ -> this tree mapping) serves it so the modem LOADS its
# 25 PDC carrier configs (qmicli --pdc-list-configs; was empty before). NOTE: modem still
# won't bring RF online (DeviceNotReady) -> no registration/data; this is a required
# prerequisite, not the full fix. See memory sunfish_modem_bringup.
if [ -d mcfg ]; then
  mkdir -p rmnt/usr/local/share/tqftp-ro
  cp -a mcfg/readonly rmnt/usr/local/share/tqftp-ro/
fi

# --- Plasma Mobile + Plasma Desktop + Steam-Deck-style mode toggle (config files) ---
# DE packages come from the recipe (`-e plasma`); the DM wiring + extra packages are in
# the chroot apt block above. Here we drop the sunfish-specific config: SDDM autologin
# (default = Plasma Mobile), and the pkexec-driven "Switch Mode" launcher that flips the
# autologin session (plasma-mobile.desktop <-> plasma.desktop) and relaunches the
# graphical stack. NOTE: a plain `systemctl restart sddm` does NOT switch — Plasma 6 runs
# kwin/plasmashell as user@ services that survive it; plasma-mode-switch ends the user
# session (loginctl terminate-user) and relaunches sddm from a transient system unit.
if [ -d plasma ]; then
  install -Dm755 plasma/plasma-mode-switch                    rmnt/usr/local/bin/plasma-mode-switch
  install -Dm644 plasma/org.mobian.plasma-mode-switch.policy  rmnt/usr/share/polkit-1/actions/org.mobian.plasma-mode-switch.policy
  install -Dm644 plasma/plasma-mode-switch.desktop            rmnt/usr/share/applications/plasma-mode-switch.desktop
  install -Dm644 plasma/zz-autologin.conf                     rmnt/etc/sddm.conf.d/zz-autologin.conf
  # Screen orientation per mode: Plasma Mobile -> portrait, Plasma Desktop -> landscape.
  # Autostart entry runs in both shells, reads the autologin Session= and rotates DSI-1
  # (native portrait panel: rotation none=portrait, right=landscape) so each toggle lands
  # in the matching orientation.
  install -Dm755 plasma/plasma-mode-orientation               rmnt/usr/local/bin/plasma-mode-orientation
  install -Dm644 plasma/plasma-mode-orientation.desktop       rmnt/etc/xdg/autostart/plasma-mode-orientation.desktop
  # Disable the KScreenLocker auto-lock + lock-on-resume system-wide. On the msm_dpu
  # (Adreno 618) driver a freshly-spawned kscreenlocker_greet cannot create its EGL
  # surface while the panel is blanked ("Could not create EGL surface" / eglSwapBuffers
  # 0x300d surface:0x0), so reboot/switch — which come up locked — strand the device on
  # a black, unrenderable lockscreen. /etc/xdg is in XDG_CONFIG_DIRS so this is the
  # home-dir-independent default; a user kscreenlockerrc still overrides it.
  install -Dm644 plasma/kscreenlockerrc                       rmnt/etc/xdg/kscreenlockerrc
  # Screenshot helper: KWin's ScreenShot2 capture hangs if the panel is DPMS-blanked
  # (waits for a frame that never comes). This wakes the display + nudges a repaint, then
  # captures via spectacle (needs kde-spectacle, from the recipe). Saves ~/Pictures/Screenshots.
  install -Dm755 plasma/screenshot                            rmnt/usr/local/bin/screenshot
fi
# --- Default to the Halcyon homescreen instead of Folio ---
# Folio's bottom app dock renders as an empty translucent band over the wallpaper when
# no favourites are pinned (its frosted-glass backdrop doesn't help on this GPU), which
# reads as a graphics glitch. Halcyon (grid homescreen) has no such dock. A fresh user's
# default homescreen comes from the mobileshell package 'defaults' file.
MSHELL_DEFAULTS=rmnt/usr/share/plasma/shells/org.kde.plasma.mobileshell/contents/defaults
if [ -f "$MSHELL_DEFAULTS" ]; then
  sed -i 's|^Containment=org.kde.plasma.mobile.homescreen.folio|Containment=org.kde.plasma.mobile.homescreen.halcyon|' "$MSHELL_DEFAULTS"
fi
# --- Keyboard/button haptics under Plasma Mobile (feedbackd theme) ---
# Plasma/KDE does not use feedbackd by default, but it works once the device theme is
# present: Mobian's stock 90-feedbackd.rules already tags the drv2624 vibrator
# (/dev/input/event3) as FEEDBACKD_TYPE=vibra with uaccess. This sunfish theme (ported
# from pmOS) defines the key-pressed/button-pressed VibraPatterns; without it feedbackd
# falls back to "default" which has no keypress haptic for this device.
if [ -d feedbackd ]; then
  install -Dm644 "feedbackd/google,sunfish.json" "rmnt/usr/share/feedbackd/themes/google,sunfish.json"
fi
# Maliit keyboard keypress haptics: ship the gsetting default key-press-feedback=true via
# the dconf system db. The vibration itself needs hfd-service + libqt5feedback5-hfd (from
# the recipe) which provide the Qt5Feedback haptic backend (VibratorFF -> drv2624);
# AccountsService AllowGeneralVibration defaults true once accounts-daemon loads hfd's
# extension at boot.
if [ -d plasma ] && [ -f plasma/dconf-maliit-haptics ]; then
  install -Dm644 plasma/dconf-maliit-haptics rmnt/etc/dconf/db/local.d/00-plasma-mobile-haptics
  mkdir -p rmnt/etc/dconf/profile
  if [ ! -f rmnt/etc/dconf/profile/user ]; then
    printf 'user-db:user\nsystem-db:local\n' > rmnt/etc/dconf/profile/user
  elif ! grep -q '^system-db:local$' rmnt/etc/dconf/profile/user; then
    echo 'system-db:local' >> rmnt/etc/dconf/profile/user
  fi
  chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin dconf update 2>/dev/null || true
fi
# maliit-keyboard ships a buggy ExtendedKeysSelector.qml (the long-press accent popup): it
# references a `Theme` object that this Debian build does not provide anywhere (used in no
# other maliit qml, no Theme module), so the popup throws "ReferenceError: Theme is not
# defined" and renders glitched. Hardcode the two colours (Breeze: highlight blue / white)
# so the popup renders. `@`-delimited sed because the colour value contains `#`.
EKS=rmnt/usr/lib/aarch64-linux-gnu/maliit/keyboard2/qml/keys/ExtendedKeysSelector.qml
if [ -f "$EKS" ]; then
  sed -i 's@color: key.highlight ? Theme.selectionColor : Theme.fontColor@color: key.highlight ? "#3daee9" : "white"@' "$EKS"
fi

# Suspend/resume works (see the qcom-wdt + fastrpc + BT-wake fixes above), so sleep is ENABLED.
# It used to be masked because resume lost the USB gadget link: NM treats usb0 as an "external"
# (assumed) device, and on resume it dropped usb0 to unmanaged->disconnected and then auto-
# activated the generic DHCP profile 'Wired connection 1' instead of usb0's own static profile.
# There is no DHCP server on that link, so the phone stayed unreachable until a reboot. The fix
# is to let usb0's own profile autoconnect and outrank the generic one. NM stores the gadget
# connection in its own state dir, so patch it there if present and fall back to a keyfile.
# hibernate stays masked: there is no swap on this device.
for t in hibernate hybrid-sleep; do ln -sf /dev/null "rmnt/etc/systemd/system/$t.target"; done
# A real keyfile in /etc, not a conf.d default: NM's generated gadget profile sets
# autoconnect=false EXPLICITLY, and connection defaults never override an explicit value.
# Deliberately NO mac-address= -- NM's own generated profile pins the gadget MAC, which would
# stop the profile matching if that MAC is ever regenerated, leaving the phone unreachable.
# Match on interface-name only.
install -Dm600 /dev/stdin rmnt/etc/NetworkManager/system-connections/usb0.nmconnection <<'EOF'
[connection]
id=usb0
uuid=25007016-8683-4e15-a9b7-fa81ee015876
type=ethernet
autoconnect=true
autoconnect-priority=100
interface-name=usb0

[ipv4]
address1=172.16.42.1/24
gateway=172.16.42.2
method=manual

[ipv6]
addr-gen-mode=default
method=link-local
EOF
# Do NOT add a system-sleep hook to "help" this along: systemd-sleep runs post hooks BEFORE
# logind announces the wake, so NM still has usb0 strictly unmanaged at that point. A hook that
# waits for the IP just blocks resume for its whole timeout and then fails; measured 78 s to
# recover with a 30 s hook vs 48 s (a ~3 s recovery) with no hook at all, for a 45 s alarm.

# -u on a freshly built image has nothing to update: the initrd for $KVER only exists once
# this has run at least once. -c creates it, -u refreshes it on a re-run.
[ -f "rmnt/boot/initrd.img-$KVER" ] && INITRAMFS_OP=-u || INITRAMFS_OP=-c
chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin /usr/sbin/update-initramfs $INITRAMFS_OP -k "$KVER"

for d in dev/pts dev sys proc; do umount "rmnt/$d"; done

echo "verifying losetup.real is util-linux (not busybox)..."
mkdir -p /tmp/initck && rm -rf /tmp/initck/*
INITRD_ABS="$PWD/rmnt/boot/initrd.img-$KVER"
( cd /tmp/initck && zstd -dc "$INITRD_ABS" | cpio -idm 'sbin/losetup.real' 'usr/sbin/losetup.real' 2>/dev/null )
LR=$(find /tmp/initck -name losetup.real | head -1)
SZ=$(wc -c < "$LR" 2>/dev/null || echo 0)
echo "losetup.real path=$LR size=$SZ"
if [ "$SZ" -gt 400000 ] || [ "$SZ" -lt 50000 ]; then
  echo "ABORT: losetup.real looks like busybox/garbage (size $SZ), not util-linux (~199120)"; exit 9
fi
echo "OK: losetup.real is util-linux"

cp "rmnt/boot/initrd.img-$KVER" newinitrd
umount rmnt
mount "${LOOP}p1" emnt
cp newinitrd emnt/initrd.img
# --- Audio+sensors kernel: sleepstate SMP2P + masked 32-pad LPI pinctrl + sec-TDM
# speaker audio (see kernel branch sunfish-audio-tdm). The dtb is built from source
# (already carries sleepstate + gpio-reserved-ranges); the fdtput blocks below remain
# as idempotent no-ops / BT-address refresh.
# Kernel image + dtb come from the build tree, not the repo (built, not committed).
# The zboot vmlinuz.efi is REQUIRED -- an uncompressed Image will NOT boot here.
# KIMG / KDTB resolved and validated by the preflight at the top of this script.
cp "$KIMG" emnt/vmlinuz.efi
cp "$KDTB" emnt/sm7150-google-sunfish.dtb
# Fast-boot console: strip serial consoles from the base entry. Routing the verbose kernel
# log out ttyMSM0/ttyGS0 @115200 synchronously (amplified by the sar.cc ADSP SSR spam)
# throttled boot to ~8 min. Keep only the framebuffer console.
# (Re-add ` console=ttyGS0,115200n8` here if you need the USB-serial debug capture.)
sed -i -e 's# console=ttyGS0,115200n8##g' -e 's# console=ttyMSM0,115200n8##g' emnt/loader/entries/mobian.conf
# IPA must stay RUNTIME-LOADABLE: the modem data path needs ipa loaded LATE, after modem
# init (see ipa-late-load.service). The modprobe.d `install ipa /bin/true` already blocks
# udev/boot autoload, so a kernel-cmdline blacklist is redundant AND would make the kernel
# refuse `modprobe -i ipa`. Strip it from the base entry if present.
sed -i 's# module_blacklist=ipa##g' emnt/loader/entries/mobian.conf
# Quiet boot. The 05-30 base ships verbose `loglevel=7 ignore_loglevel` (+ a DUPLICATED
# watchdog.open_timeout=0) which floods the throttled console -> ~8 min boot. Normalise
# robustly (idempotent on re-run, works whatever the base state): strip the verbose flags,
# dedup watchdog.open_timeout=0, then ensure exactly one `quiet` right after it.
sed -i -E 's#( loglevel=7| ignore_loglevel| quiet)##g' emnt/loader/entries/mobian.conf
sed -i -E 's#  +# #g' emnt/loader/entries/mobian.conf
sed -i -E 's#( watchdog\.open_timeout=0)+# watchdog.open_timeout=0#' emnt/loader/entries/mobian.conf
grep -q 'watchdog.open_timeout=0' emnt/loader/entries/mobian.conf || sed -i 's# rootwait# rootwait watchdog.open_timeout=0#' emnt/loader/entries/mobian.conf
sed -i 's# watchdog\.open_timeout=0# watchdog.open_timeout=0 quiet#' emnt/loader/entries/mobian.conf
# fw_devlink defaults to sync_state=strict, which merely PRINTS "sync_state() pending due to X"
# and waits forever for X to bind. Three consumers on this device never bind (venus is
# blacklisted, ipa is late-loaded, and 506a000.gmu has no driver at all because mainline's
# adreno grabs the GMU node with of_find_device_by_node instead of binding it). The result was
# that gcc + gpucc NEVER ran clk_sync_state, so their unused clocks were never gated, and the
# NoC/rpmhpd clamps only lifted if something happened to bind later. `timeout` forces sync_state
# once the deferred-probe timeout expires (CONFIG_DRIVER_DEFERRED_PROBE_TIMEOUT=10 is set).
# ★★★ DO NOT re-add fw_devlink.sync_state=timeout (2026-07-31). On the v7.2 kernel it stops
# the boot dead: the initramfs never reaches switch_root, so the bootloader-armed watchdog
# resets the SoC ~70 s in, forever. The signature is a device that pings, answers rescue
# dropbear on 2222 but refuses 22, with /root unmounted even though `subpart: offsetloop rc=0`
# and blkid both succeeded and a manual `mount -t ext4 /dev/loop0 /root` works fine.
# It is also no longer needed: the reason it was added was that camss/venus/gmu never bound,
# so gcc+gpucc never ran clk_sync_state. On v7.2 camss DOES bind (real qcom,sm7150-camss
# support), so the "sync_state() pending due to ace0000.camss" clamp lifts on its own.
# Strip it if a base image carries it.
sed -i -E 's# fw_devlink\.sync_state=[^ ]*##g' emnt/loader/entries/mobian.conf
# root is mounted via an OFFSET loop on userdata -> resolve by fs UUID (PARTLABEL/PARTUUID don't apply to a bare-fs loop)
sed -i "s#root=PARTLABEL=mobian_root#root=UUID=$RUUID#" emnt/loader/entries/mobian.conf
sed -i "s#root=UUID=[^ ]* rw#root=UUID=$RUUID rw#" emnt/loader/entries/mobian.conf
echo "loader options now:"; grep '^options' emnt/loader/entries/mobian.conf
# Bluetooth: WCN3990 has no BD address in NVM, so hci0 comes up unconfigured (DOWN RAW).
# Inject a stable locally-administered local-bd-address into the boot dtb (loaded via the
# loader 'devicetree' line) so hci_qca configures hci0 at probe. Bytes are little-endian
# (= display 02:91:00:5f:00:01). wcn-bt.service remains as a runtime fallback.
BT_NODE=/soc@0/geniqup@8c0000/serial@88c000/bluetooth
if fdtget emnt/sm7150-google-sunfish.dtb "$BT_NODE" compatible >/dev/null 2>&1; then
  fdtput -t bx emnt/sm7150-google-sunfish.dtb "$BT_NODE" local-bd-address 0x01 0x00 0x5f 0x00 0x91 0x02
  echo "dtb local-bd-address: $(fdtget -t bx emnt/sm7150-google-sunfish.dtb "$BT_NODE" local-bd-address 2>&1)"
else
  echo "WARN: bluetooth node not found in dtb, skipping local-bd-address"
fi
# ADSP: the SEE firmware's remote_proc_state sensor needs the AP-side "sleepstate" SMP2P
# outbound entry. Without it CHRE watchdog-kills the sensor PD every ~10s (sar.cc:27) and the
# sound card tears down with it. Add the smp2p-adsp sleepstate-out entry (idempotent).
D=emnt/sm7150-google-sunfish.dtb
if ! fdtget "$D" /smp2p-adsp/sleepstate-out qcom,entry-name >/dev/null 2>&1; then
  fdtput -c "$D" /smp2p-adsp/sleepstate-out
  fdtput -t s "$D" /smp2p-adsp/sleepstate-out qcom,entry-name sleepstate
  fdtput -t u "$D" /smp2p-adsp/sleepstate-out "#qcom,smem-state-cells" 1
fi
echo "dtb sleepstate entry: $(fdtget "$D" /smp2p-adsp/sleepstate-out qcom,entry-name 2>&1)"
# --- U-Boot dual-boot UKIs: (re)build the three Unified Kernel Images the U-Boot boot menu
# loads off the ESP -- mobian.efi (self-contained normal boot / shell recovery),
# slotflip.efi (the "Android (slot B)" menu entry: flip A/B + reboot into ABL) and
# slotflip-test.efi (a harmless slotflip=a no-op flip, for testing). Built HERE, AFTER the
# BT-address + sleepstate fdtput edits above, so every UKI embeds the SAME final
# vmlinuz.efi/initrd.img/dtb that Mobian itself boots. A fresh image that skipped this would
# silently ship without slotflip.efi and the U-Boot Android entry would dead-end.
# ukify is aarch64 (needs linuxaa64.efi.stub from systemd-boot-efi), so it runs in the
# qemu-binfmt chroot on rmnt (re-mounted here; rmnt was unmounted for the ESP work). The
# chroot can't see emnt, so stage the inputs into rmnt/tmp/uki, build, copy the .efi out.
# ukify + stub come from forky: trixie's systemd-ukify is unsatisfiable against the image's
# systemd/python3. Install systemd-boot-efi (EFI binaries only), NOT systemd-boot (its
# kernel hooks would touch the ESP). RUUID is reused, not hardcoded. Fail loud on any miss.
mount "${LOOP}p2" rmnt
for d in proc sys dev dev/pts; do mount --bind "/$d" "rmnt/$d"; done
[ -x rmnt/usr/local/sbin/slotflip ] || { echo "FATAL: rmnt/usr/local/sbin/slotflip missing; slotflip.efi would panic with no init" >&2; exit 1; }
rm -rf rmnt/tmp/uki; mkdir -p rmnt/tmp/uki
cp emnt/vmlinuz.efi emnt/initrd.img emnt/sm7150-google-sunfish.dtb rmnt/tmp/uki/
RESOLV_LINK=
[ -L rmnt/etc/resolv.conf ] && RESOLV_LINK=$(readlink rmnt/etc/resolv.conf)
rm -f rmnt/etc/resolv.conf; cp /etc/resolv.conf rmnt/etc/resolv.conf
CL="root=UUID=$RUUID rw rootwait watchdog.open_timeout=0"
# NB: the chroot body is single-quoted (sh -ec '...') -- keep it apostrophe-free (a lone '
# would truncate the script, a bug that once silently skipped the whole chroot). Cmdlines
# are passed in as env vars (expanded by THIS shell, where $RUUID/$CL live) so the body
# needs no host-side expansion at all.
chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive \
  CL_MOBIAN="$CL quiet console=tty0" \
  CL_FLIP="$CL console=tty0 init=/usr/local/sbin/slotflip slotflip=b" \
  CL_TEST="$CL console=tty0 init=/usr/local/sbin/slotflip slotflip=a" \
  sh -ec '
  printf "deb http://deb.debian.org/debian forky main\n" > /etc/apt/sources.list.d/forky.list
  printf "Package: *\nPin: release n=forky\nPin-Priority: 100\n" > /etc/apt/preferences.d/99-forky-low
  apt-get update
  apt-get install -y --no-install-recommends -t forky systemd-ukify systemd-boot-efi
  cd /tmp/uki
  for spec in "mobian.efi=$CL_MOBIAN" "slotflip.efi=$CL_FLIP" "slotflip-test.efi=$CL_TEST"; do
    out=${spec%%=*}; cl=${spec#*=}
    ukify build --linux=vmlinuz.efi --initrd=initrd.img \
      --devicetree=sm7150-google-sunfish.dtb --cmdline="$cl" --output="$out"
  done
'
rm -f rmnt/etc/resolv.conf
[ -n "$RESOLV_LINK" ] && ln -s "$RESOLV_LINK" rmnt/etc/resolv.conf
for f in mobian.efi slotflip.efi slotflip-test.efi; do
  src="rmnt/tmp/uki/$f"
  [ -s "$src" ] || { echo "FATAL: ukify did not produce $f" >&2; exit 1; }
  sz=$(wc -c < "$src")
  [ "$sz" -gt 20971520 ] || { echo "FATAL: $f is only $sz bytes (<20 MB); UKI build looks broken" >&2; exit 1; }
  cp "$src" "emnt/$f"
done
rm -rf rmnt/tmp/uki
echo "=== U-Boot dual-boot verification ==="
[ -x rmnt/usr/local/sbin/slotflip ] || { echo "FATAL: rmnt/usr/local/sbin/slotflip not executable" >&2; exit 1; }
sh -n rmnt/usr/local/sbin/slotflip
ls -l rmnt/usr/local/sbin/slotflip rmnt/usr/local/sbin/slotattrs
ls -l emnt/mobian.efi emnt/slotflip.efi emnt/slotflip-test.efi
for d in dev/pts dev sys proc; do umount "rmnt/$d"; done
umount rmnt
sync
umount emnt
losetup -d "$LOOP"
rm -f userdata-nested.simg
img2simg nested.img userdata-nested.simg
rm -f nested.img newinitrd
# Convenience so the build user can read the artifact without sudo; the account only exists
# on the laptop, and by this point the image is already finished, so never fail the run on it.
chown realni:realni userdata-nested.simg 2>/dev/null || true
ls -la userdata-nested.simg
echo PATCH_DONE
