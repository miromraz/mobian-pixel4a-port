#!/bin/sh
# Create the nested-GPT `userdata-nested.simg` from scratch.
#
# This is the missing first half of the image pipeline: patch.sh only ever *edits* a nested
# image (simg2img, mount p1/p2, ...), so without this there is nothing for it to open. The
# original template came from pmbootstrap; this builds the same layout directly.
#
# Layout is NOT free to change:
#   4096-byte logical sectors, p1 EF00 "mobian_boot" 256..131327 (512 MiB, FAT32),
#   p2 8300 "mobian_root" from 131328. work/scripts/subpartitions hardcodes
#   ROOT_OFFSET=537919488 = 131328 * 4096, so p2 must start exactly there.
#
# The ESP gets systemd-boot + a loader entry only; patch.sh installs the kernel, dtb,
# initrd and UKIs and rewrites the entry's root=UUID.
#
#   WORK=<dir> ROOTFS_TAR=<debos rootfs tarball> FWDIR=<firmware-google-sunfish clone> \
#     sh work/build-tools/make-nested-image.sh
set -e
cd "${WORK:-.}"
OUT=${OUT:-userdata-nested.simg}
SECTORS=${SECTORS:-1280000}          # * 4096 = 5.0 GB, grown to fill userdata on first boot
ROOT_START=131328

missing=
[ -n "$ROOTFS_TAR" ] || missing="$missing\n  ROOTFS_TAR=<debos rootfs-arm64-plasma-nonfree.tar.gz>"
[ -z "$ROOTFS_TAR" ] || [ -f "$ROOTFS_TAR" ] || missing="$missing\n  ROOTFS_TAR=$ROOTFS_TAR (no such file)"
[ -n "$FWDIR" ] || missing="$missing\n  FWDIR=<clone of github.com/sm7150-mainline/firmware-google-sunfish>"
[ -z "$FWDIR" ] || [ -d "$FWDIR/lib/firmware" ] || missing="$missing\n  FWDIR=$FWDIR (no lib/firmware inside)"
for t in sgdisk mkfs.vfat mkfs.ext4 img2simg losetup; do
  command -v "$t" >/dev/null 2>&1 || missing="$missing\n  $t (install gdisk / dosfstools / e2fsprogs / android-sdk-libsparse-utils)"
done
if [ -n "$missing" ]; then
  printf 'FATAL: cannot build the nested image:%b\n' "$missing" >&2; exit 1
fi
[ "$(id -u)" = 0 ] || { echo "FATAL: needs root (loop-mounts a GPT)" >&2; exit 1; }

rm -f nested.img "$OUT"
truncate -s $((SECTORS * 4096)) nested.img
LOOP=$(losetup --sector-size 4096 --show -f nested.img)
echo "loop=$LOOP"
cleanup() {
  umount -q emnt 2>/dev/null
  for d in dev/pts dev sys proc; do umount -q "rmnt/$d" 2>/dev/null; done
  umount -q rmnt 2>/dev/null
  losetup -d "$LOOP" 2>/dev/null
}
trap cleanup EXIT

sgdisk -o \
  -n 1:256:$((ROOT_START - 1)) -t 1:EF00 -c 1:mobian_boot \
  -n 2:$ROOT_START:0           -t 2:8300 -c 2:mobian_root "$LOOP" >/dev/null
partx -u "$LOOP" 2>/dev/null || partprobe "$LOOP" 2>/dev/null || true
# -P/partx scans the table but it is udev that makes the /dev nodes, and a container has no
# udev; stale nodes from an earlier run point at dead minors. Match against sysfs. (Same
# dance as patch.sh.)
for p in /sys/block/"${LOOP##*/}"/*p[0-9]*; do
  n="/dev/${p##*/}"; mm=$(tr ':' ' ' < "$p/dev")
  [ "$(stat -Lc '%Hr %Lr' "$n" 2>/dev/null)" = "$mm" ] && continue
  rm -f "$n"; mknod "$n" b $mm
done
sgdisk -p "$LOOP"

mkfs.vfat -S 4096 -F 32 -n MOBIAN_ESP "${LOOP}p1" >/dev/null
mkfs.ext4 -q -b 4096 -L rootfs -F "${LOOP}p2"

mkdir -p rmnt emnt
mount "${LOOP}p2" rmnt
echo "=== unpack rootfs ==="
tar -xpzf "$ROOTFS_TAR" -C rmnt
# Firmware from the public sm7150-mainline package. It ships a `lib/firmware` tree; install
# it as usr/lib/firmware -- on Debian /lib is a SYMLINK to /usr/lib and unpacking a lib/
# member over it replaces the symlink and takes the dynamic loader with it.
echo "=== install vendor firmware ==="
mkdir -p rmnt/usr/lib/firmware
cp -a "$FWDIR"/lib/firmware/. rmnt/usr/lib/firmware/
[ -d "$FWDIR/usr/share/qcom" ] && { mkdir -p rmnt/usr/share; cp -a "$FWDIR"/usr/share/qcom rmnt/usr/share/; }
[ -s rmnt/usr/lib/firmware/qcom/sm7150/google/sunfish/adsp.mbn ] || {
  echo "FATAL: adsp.mbn did not land in the image" >&2; exit 1; }

echo "=== systemd-boot onto the ESP ==="
for d in proc sys dev dev/pts; do mount --bind "/$d" "rmnt/$d"; done
RESOLV_LINK=
[ -L rmnt/etc/resolv.conf ] && RESOLV_LINK=$(readlink rmnt/etc/resolv.conf)
rm -f rmnt/etc/resolv.conf; cp /etc/resolv.conf rmnt/etc/resolv.conf
chroot rmnt /usr/bin/env PATH=/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive \
  sh -ec 'apt-get update; apt-get install -y --no-install-recommends systemd-boot-efi'
rm -f rmnt/etc/resolv.conf
[ -n "$RESOLV_LINK" ] && ln -s "$RESOLV_LINK" rmnt/etc/resolv.conf
STUB=rmnt/usr/lib/systemd/boot/efi/systemd-bootaa64.efi
[ -s "$STUB" ] || { echo "FATAL: $STUB missing after systemd-boot-efi install" >&2; exit 1; }
mount "${LOOP}p1" emnt
install -Dm644 "$STUB" emnt/EFI/BOOT/BOOTAA64.EFI
mkdir -p emnt/loader/entries
printf 'default mobian\ntimeout 3\nconsole-mode max\n' > emnt/loader/loader.conf
# patch.sh rewrites root=PARTLABEL=mobian_root to the real root fs UUID (the root is reached
# through a bare offset loop, which has no PARTLABEL) and normalises the rest of the cmdline.
printf 'title Mobian (sunfish)\nlinux /vmlinuz.efi\ninitrd /initrd.img\ndevicetree /sm7150-google-sunfish.dtb\noptions root=PARTLABEL=mobian_root rw rootwait console=tty0\n' \
  > emnt/loader/entries/mobian.conf
umount emnt
for d in dev/pts dev sys proc; do umount "rmnt/$d"; done
sync; umount rmnt
losetup -d "$LOOP"; trap - EXIT

echo "=== repack ==="
img2simg nested.img "$OUT"
rm -f nested.img
ls -la "$OUT"
echo "NESTED_IMAGE_DONE  -- now run work/patch.sh with the same WORK"
