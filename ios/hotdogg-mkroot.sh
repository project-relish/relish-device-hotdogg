#!/bin/bash
# Build a complete iOS 27.2 root for hotdogg in one go (2026-11-29): its own firmware tree (tools/hotdogg-extras.sh),
# then tools/mkios27root-mac.sh with this repository's userland, the Metal bundle and an 80 GiB volume for `ios27`
# (80.02 GiB: the last 16 MiB stay free for the kernel log ring and the boot menu's block). Writes nothing to the phone.
#
#   tools/hotdogg-mkroot.sh                -> RESEARCH/ios27-root-hotdogg.simg (+ .cdr, .sparseimage)
#
# RESEARCH=  the iOS 27.2 tars, overlays and extras/ (default research/ios27.2; docs/hotdogg-install.md step 4)
# METAL_BUNDLE= the NativeAdrenoMetal.bundle build (default work/UniXNU/build/adreno-metal-plugin27/...)
# FW=        the firmware tree (default backup/hotdogg-fw, made from the EDL backup when missing; TFA_CNT= etc. as
#            tools/hotdogg-extras.sh)
# SIZE=      volume size (default 80g)
# Needs sudo (the builder sets owners). The result holds this phone's EFS (IMEI): never share it.
set -euo pipefail
cd "$(dirname "$0")/.."
REPO=$PWD
abs() { case "$1" in /*) echo "$1" ;; *) echo "$REPO/$1" ;; esac; }
RESEARCH=$(abs "${RESEARCH:-research/ios27.2}")
FW=$(abs "${FW:-backup/hotdogg-fw}")
MB=$(abs "${METAL_BUNDLE:-work/UniXNU/build/adreno-metal-plugin27/NativeAdrenoMetal.bundle}")
[ -f "$RESEARCH/os-root.tar" ] || { echo "no iOS 27.2 tars in $RESEARCH (set RESEARCH=)" >&2; exit 1; }
[ -f "$MB/NativeAdrenoMetal" ] || { echo "no NativeAdrenoMetal bundle at $MB (set METAL_BUNDLE=)" >&2; exit 1; }
for t in wland netsvc btbridge mgtool sweet-displayd adspd tfa rebootbl; do
	[ -f userland/out/$t ] || { echo "userland/out/$t missing: run sh userland/build.sh" >&2; exit 1; }
done
grep -aq "IODeviceTree:/sweet-board" userland/out/wland || { echo "userland/out/wland has no hotdogg support: rebuild it" >&2; exit 1; }
[ -d "$FW" ] || bash tools/hotdogg-extras.sh "$FW"
[ -f "$FW/sdx55m/sbl1.mbn" ] && [ -f "$FW/modem/2bdwlan.t0a" ] && [ -f "$FW/gpu/a640_zap.mdt" ] ||
	{ echo "$FW is incomplete: remove it and run again" >&2; exit 1; }
# FS=apfs (2026-12-07): APFS container for the root file on userdata -> RESEARCH/ios27-root-hotdogg-apfs.apfs
if [ "${FS:-hfs}" = apfs ]; then
	IOS27_RESEARCH="$RESEARCH" ROOT_NAME=ios27-root-hotdogg-apfs EXTRAS_FW="$FW" USERLAND_OUT="$REPO/userland/out" \
		METAL_BUNDLE="$MB" FS=apfs bash tools/mkios27root-mac.sh "${SIZE:-39g}"
	echo
	echo "APFS container: ${OUT_DIR:-$RESEARCH}/ios27-root-hotdogg-apfs.apfs (into /data/apple/apple.img: tools/rootfile-simg.py)"
	exit 0
fi
IOS27_RESEARCH="$RESEARCH" ROOT_NAME=ios27-root-hotdogg EXTRAS_FW="$FW" USERLAND_OUT="$REPO/userland/out" \
	METAL_BUNDLE="$MB" bash tools/mkios27root-mac.sh "${SIZE:-80g}"
echo
echo "root: $RESEARCH/ios27-root-hotdogg.simg"
echo "flash (replaces everything on ios27): fastboot flash -S 512M ios27 $RESEARCH/ios27-root-hotdogg.simg"
