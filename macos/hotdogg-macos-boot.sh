#!/bin/bash
# macOS 27 boot image for hotdogg (OnePlus 7T Pro 5G McLaren), root on APFS in /data/apple/macos.img (2026-12-08).
# Same chain as the iOS APFS root (apfs branch tools/apfsroot-build.sh), with the macOS kernel:
#   1. macOS kernel from the shared xnu-12377 tree (tools/mkmacos27kernel.sh, BUILD/obj-macos27-sweet)
#   2. macOS's own kexts from the 26B123 KDK prelinked into it by name (tools/kext-prelink.py; kexts/apfs-boot.txt is
#      APFS + corecrypto, KEXTS=FILE another list), with the checked code patches in kexts/patches.txt
#   3. hotdogg ADT with the macOS root file's extent map (mkadt.py --rootfile-map), boot-args for macOS (no console/debug
#      arguments: they paint kernel text over the UI), one payload in the stock boot wrapper with the hotdogg shim.
#
#   tools/hotdogg-macos-boot.sh MACOS_MAP VERSION      e.g. tools/hotdogg-macos-boot.sh ../../outputs/macos.img.map 1
#     -> ../../outputs/hotdogg-boot_b-macos-vVERSION.img   (flash to boot_b in place of the iOS image while testing:
#        the menu image cannot hold both payloads, ABL's ramdisk room is ~46 MiB and each APFS payload is ~40 MB)
#
# Runs on the Mac. The image tools come from the main checkout (H, the apfs branch, two levels up): only this script
# and the macOS kernel/root are macos27 work. Writes nothing to the phone.
set -euo pipefail
[ $# -ge 2 ] || { sed -n '2,16p' "$0"; exit 1; }
abs() { case "$1" in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
MAP=$(abs "$1"); V=$2
[ -f "$MAP" ] || { echo "no map $MAP (pull /data/apple/macos.img.map)" >&2; exit 1; }
WT="$(cd "$(dirname "$0")/.." && pwd)"          # this worktree (macos27)
H="$(cd "$WT/../.." && pwd)"                    # main checkout (apfs branch): image tools, shim, backup
W="$(cd "$H/.." && pwd)"                        # ~/Documents/Codex/2026-11-06/ok/work
X=$W/ios-sweet-latest/work/xnu-12377
R=$W/ios-sweet-latest/research/ios27.2/apfs-prelink
OUT=$H/outputs

echo "== 1/3 macOS kernel"
bash "$WT/tools/mkmacos27kernel.sh"
K=$X/BUILD/obj-macos27-sweet/DEVELOPMENT_ARM64_SWEET/kernel.development.sweet
[ -f "$K" ] || K=$X/BUILD/obj-macos27-sweet/DEVELOPMENT_ARM64_SWEET/mach.development.sweet
[ -f "$K" ] || { echo "no macOS kernel under $X/BUILD/obj-macos27-sweet" >&2; exit 1; }
KS=$X/BUILD/obj-macos27-sweet/DEVELOPMENT_ARM64_SWEET/mach.development.sweet
[ -f "$KS" ] || KS=$K
shasum -a 256 "$K"

echo "== 2/3 native macOS kexts prelinked into the kernel (tools/kext-prelink.py, 26B123 KDK, bound by name)"
# 2026-12-08: the kernel is a stock-ABI macOS build again (padded vtables, IOStorageFamily in its macOS variant), so the
# iOS 24B119 APFS kext no longer fits; macOS's own kexts from the KDK do. KEXTS = the kext list (default: APFS boot set).
KDK=${KDK:-$H/work/kdk-26B123/KDK.pkg/Payload/System/Library/Extensions}
KEXTS=${KEXTS:-$WT/kexts/usb-host.txt}       # 2026-12-08: APFS boot set + USB host (kexts/apfs-boot.txt = APFS only)
[ -d "$KDK" ] || { echo "no KDK at $KDK (expand Kernel_Debug_Kit_27.2_build_26B123.dmg there)" >&2; exit 1; }
rm -rf "$OUT/macos-prelink-v$V"
# 2026-12-08: our own kexts (kexts/SweetUSBPCI: the DWC3 as a PCI xHCI for AppleUSBXHCIPCI), built for this kernel;
# a kext list names them as $SWEETKEXTS/NAME.kext
export SWEETKEXTS="$OUT/macos-sweetkexts-v$V"
rm -rf "$SWEETKEXTS"; mkdir -p "$SWEETKEXTS"
bash "$WT/kexts/SweetUSBPCI/build.sh" "$SWEETKEXTS"
python3 "$WT/tools/kext-prelink.py" --kernel "$KS" --kdk "$KDK" --kexts "$KEXTS" --patches "$WT/kexts/patches.txt" \
	--lower-script "$W/ios-sweet-latest/tools/pac/lower-macho.py" --outdir "$OUT/macos-prelink-v$V"
PK="$OUT/macos-prelink-v$V/mach.development.sweet.kexts"
[ -f "$PK" ] || { echo "the prelink made no kernel in $OUT/macos-prelink-v$V" >&2; exit 1; }
cd "$H"

echo "== 3/3 boot image"
python3 tools/mkadt.py shim/out/hotdogg-macos.adt --hotdogg --identity d73 --scale2 --rootfile-map "$MAP"
# Machine's chip name for About This Mac (machdep.cpu.brand_string = /product product-soc-name)
python3 - shim/out/hotdogg-macos.adt <<'PY'
import struct, sys
path = sys.argv[1]; d = bytearray(open(path, 'rb').read()); done = []
def walk(o, top):
    start = o; np_, nc = struct.unpack_from('<II', d, o); o += 8; props = []
    for _ in range(np_):
        name = bytes(d[o:o + 32]).split(b'\0')[0].decode(); ln = struct.unpack_from('<I', d, o + 32)[0] & 0x7fffffff
        props.append((name, o + 36, ln)); o += 36 + ((ln + 3) & ~3)
    nm = next((bytes(d[v:v + l]).rstrip(b'\0').decode() for n, v, l in props if n == 'name'), '')
    if nm == 'product' and top and not any(n == 'product-soc-name' for n, v, l in props):
        soc = b'Qualcomm Snapdragon 855+\0'
        prop = b'product-soc-name'.ljust(32, b'\0') + struct.pack('<I', len(soc)) + soc + b'\0' * ((-len(soc)) % 4)
        d[o:o] = prop; struct.pack_into('<I', d, start, np_ + 1); o += len(prop); done.append('product-soc-name')
    for _ in range(nc):
        o = walk(o, nm == 'device-tree')
    return o
walk(0, False); open(path, 'wb').write(d); print('ADT /product:', ', '.join(done) or 'unchanged')
PY
# The iOS APFS image's boot-args, made macOS's: no console/debug/iOS-only arguments; root = the macOS file on userdata.
ARGS="cpus=8 bingrade=0x100000c:2 sweettouch=1 sweetkeys=1 sweetusb=2 wdt=-1 sweettime=$(date +%s) rd=ufsroot0 \
ufsroot=userdata ufsrw=1 rootrw=1 launchd_unsecure_cache=1 sweetgpu=11 sweetbattery=2 sweetpmem=1 sweetwifid=1 guacwifi=wlfw \
sweetfb_hz=60 sweetmtl=3 sweetcpufreq=3 sweetfbgpu=1 sweetfbatswap=1 sweetfb_hwvsync=1 sweetaudio=0 sweetmailbox=1 \
sweetboxroot=1 sweetboxpart=rawdump validation_disables=0x10 sc=1 sweetfb_scale=2 thid_should_crash=0 sweetabp=3 \
sweetpcie1dma=1 sweetapfstest=1 sweetfb_dp=1 ${EXTRA_ARGS:-}"
# CONSOLE=1 (first boots): verbose boot with the kernel console on screen (-v keepsyms=1, sweetquiet=0 unmutes kprintf),
# the way the iOS test images do. Without it no console/debug argument may reach a macOS image: they paint kernel
# text over the UI.
if [ "${CONSOLE:-0}" = 1 ]; then
	ARGS="$ARGS -v keepsyms=1 sweetquiet=0"
else
	for f in -v keepsyms=1 debug=0xc serial=3 diag=1 sweetfb_noconsole=1; do
		case " $ARGS " in *" $f "*) echo "forbidden boot-arg $f in a macOS image" >&2; exit 1;; esac
	done
fi
[ ${#ARGS} -le 607 ] || { echo "boot-args are ${#ARGS} bytes; maximum is 607" >&2; exit 1; }
echo "boot-args (${#ARGS} bytes): $ARGS"
python3 tools/mkpayload.py "$PK" shim/out/hotdogg-macos.adt shim/out/payload-hotdogg-macos.bin --cmdline "$ARGS" \
	--extra-segments "$OUT/macos-prelink-v$V/extra-segments.json"
python3 tools/mkguacboot.py backup/edl-a12/dumps/lun4/boot_a.bin shim/out/Image.hotdogg-recmenu-green \
	"$OUT/hotdogg-boot_b-macos-v$V.img" --ramdisk shim/out/payload-hotdogg-macos.bin
ls -l "$OUT/hotdogg-boot_b-macos-v$V.img"
shasum -a 256 "$OUT/hotdogg-boot_b-macos-v$V.img"
