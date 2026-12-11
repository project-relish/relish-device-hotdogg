#!/bin/bash
# Build SweetUSBPCI.kext (macOS 27 on hotdogg): Apple clang, arm64e, against this kernel's exported headers
# (xnu-12377 BUILD/obj-macos27-sweet/EXPORT_HDRS + EXTERNAL_HEADERS) and IOPCIFamily-726.0.5's headers (vendored
# here; their IOPCIBridge vtable and IOPCIHostBridge size match the 26B123 KDK binary). tools/kext-prelink.py
# lowers its PAC like the KDK kexts. Usage: bash kexts/SweetUSBPCI/build.sh OUTDIR  -> OUTDIR/SweetUSBPCI.kext
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:?usage: build.sh OUTDIR}"
W="$(cd "$HERE/../../../../.." && pwd)"                 # ~/Documents/Codex/2026-11-06/ok/work
X="${XNU:-$W/ios-sweet-latest/work/xnu-12377}"
H="${XNU_EXPORT_HDRS:-$X/BUILD/obj-macos27-sweet/EXPORT_HDRS}"   # Relish build.sh sets both
[ -d "$H" ] || { echo "no $H (build the macOS kernel first)" >&2; exit 1; }
RES="$(xcrun --sdk macosx clang -print-resource-dir)/include"
CXX="xcrun --sdk macosx clang++"
FLAGS=(-target arm64e-apple-macos27.0 -std=gnu++17 -Os -fapple-kext -mkernel -ffreestanding -fno-common
	-DKERNEL -DKERNEL_PRIVATE -DPRIVATE -DDRIVER_PRIVATE -nostdinc -nostdinc++ -isystem "$RES"
	-I"$X/EXTERNAL_HEADERS" -I"$HERE/shim" -I"$HERE/iopcifamily-726.0.5"
	-I"$H/iokit" -I"$H/libkern" -I"$H/osfmk" -I"$H/bsd" -I"$H/pexpert" -I"$H/san" -I"$H/security" -I"$H/libsa"
	-I"$H/config" -Wall -Wno-unused-parameter -Wno-deprecated-declarations -Wno-unused-private-field
	-Wno-inconsistent-missing-override -Wno-nullability-completeness)
K="$OUT/SweetUSBPCI.kext"
rm -rf "$K"; mkdir -p "$K/Contents/MacOS"
$CXX "${FLAGS[@]}" -c -o "$OUT/SweetUSBPCI.o" "$HERE/SweetUSBPCI.cpp"
$CXX -target arm64e-apple-macos27.0 -nostdlib -Wl,-kext -Wl,-dead_strip -o "$K/Contents/MacOS/SweetUSBPCI" \
	"$OUT/SweetUSBPCI.o"
cp "$HERE/Info.plist" "$K/Contents/Info.plist"
xcrun otool -hv "$K/Contents/MacOS/SweetUSBPCI" | tail -1
xcrun dyld_info -fixups "$K/Contents/MacOS/SweetUSBPCI" 2>/dev/null | head -3 || true
echo "$K"
