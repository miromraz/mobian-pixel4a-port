# Build tools — debos Plasma image → flashable nested-simg

Helpers used to turn a debos-built Plasma rootfs into a flashable sunfish image and
get it onto the device over a flaky USB link. Both have hardcoded paths under
`/home/realni/pixel-a4-linux/mobian/work/` (the live build dir) — adjust if relocated.

## Pipeline (full debos Plasma rebuild)
1. `cd recipe && sudo ./build.sh -t google-sunfish -e plasma` -> `rootfs-arm64-plasma-nonfree.tar.gz`.
   (`--disable-fakemachine` on a box with no /dev/kvm.)
2. `make-nested-image.sh` -- build the nested GPT from scratch: 4096-byte-sector GPT,
   512 MiB FAT32 ESP with systemd-boot, ext4 root holding the debos rootfs + the vendor
   firmware. Needs `ROOTFS_TAR` and `FWDIR` (a clone of sm7150-mainline/firmware-google-sunfish).
3. `bash patch.sh` (the one in ../) -- applies all device + Plasma fixes, installs the kernel,
   modules, dtb and initrd, and produces the final flashable `userdata-nested.simg`.

`prep-plasma-base.sh` is the *incremental* variant of step 2: it swaps the rootfs inside an
image you already have and keeps its ESP, which is quicker when only the rootfs changed.
It cannot bootstrap -- it needs an existing `userdata-nested.simg`. Use `make-nested-image.sh`
for a first build.

## Flashing (marginal-USB resilient)
`resumable-flash.py` — sunfish fastboot USB drops under sustained transfer, and plain
`fastboot flash` restarts from scratch on every drop so it never finishes. This splits
the raw image into independent small Android-sparse pieces (each writes only its region
via DONT_CARE chunks) and retries only the failed piece. 32MB pieces completed with zero
failures. Usage: `simg2img userdata-nested.simg userdata-raw.img` first, then
`python3 resumable-flash.py [start_piece_index]`. After: `fastboot --set-active=a; fastboot reboot`.
