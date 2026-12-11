#!/bin/bash
# Build hotdogg's persistent SWEETBOX files. This script only creates the local box;
# it never flashes or installs anything on a device. Firmware/EFS inputs stay under backup/.
# Usage: tools/hotdogg-wifi-box.sh OUT.img [1|2]
#   part 1: current WLAN/rmtfs payload + SDX55 images except full qdsp6sw + qdsp6sw.mbn.0 (32 MiB)
#   part 2: qdsp6sw.mbn.1 only (remaining bytes); install part 1 before part 2.
set -euo pipefail
[ $# -ge 1 ] && [ $# -le 2 ] || { sed -n '2,8p' "$0"; exit 1; }
OUT=$1
PART=${2:-1}
case "$PART" in 1|2) ;; *) echo "part must be 1 or 2" >&2; exit 2 ;; esac
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
cd "$(dirname "$0")/.."
B=backup/edl-a12
FW=$B/modem_a-fat/image
S55=$FW/sdx55m
LIMIT=$((64 * 1024 * 1024))
TMP=$(mktemp -d /private/tmp/hotdogg-sahara-box.XXXXXX)
trap 'rm -rf "$TMP"' EXIT
split_qdsp() {
	python3 - "$1" "$2" "$3" "$4" <<'PY'
import sys
src, dst, offset, length = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
with open(src, "rb") as inp, open(dst, "wb") as out:
    inp.seek(offset)
    remaining = length
    while remaining:
        chunk = inp.read(min(1024 * 1024, remaining))
        if not chunk:
            raise SystemExit(f"short qdsp6sw source at offset {offset + length - remaining:#x}")
        out.write(chunk)
        remaining -= len(chunk)
PY
}
[ -f "$FW/modem.mdt" ] || python3 backup/fat16x.py "$B/dumps/lun4/modem_a.bin" "$B/modem_a-fat" image
grep -aq "IODeviceTree:/sweet-board" userland/out/wland 2>/dev/null || {
	echo "userland/out/wland is missing/old: run userland/build.sh first" >&2; exit 1;
}
mkdir -p "$(dirname "$OUT")"
args=()
add() { args+=("$1" "$2"); }
if [ "$PART" = 2 ]; then
	if [ -f "$S55/qdsp6sw.mbn.1" ]; then
		Q1=$S55/qdsp6sw.mbn.1
	else
		[ -f "$S55/qdsp6sw.mbn" ] || { echo "missing qdsp6sw.mbn" >&2; exit 1; }
		split_qdsp "$S55/qdsp6sw.mbn" "$TMP/qdsp6sw.mbn.1" $((32 * 1024 * 1024)) "$(($(stat -f %z "$S55/qdsp6sw.mbn") - 32 * 1024 * 1024))"
		Q1=$TMP/qdsp6sw.mbn.1
	fi
	[ -s "$Q1" ] || { echo "qdsp6sw part 2 is empty" >&2; exit 1; }
	add ROOT/private/var/local/fw/sdx55m/qdsp6sw.mbn.1 "$Q1"
else
	add ROOT/private/var/local/bin/wland userland/out/wland
	for f in "$FW"/modem.mdt "$FW"/modem.b[0-9][0-9] "$FW"/wlanmdsp.mbn "$FW"/modemuw.jsn "$FW"/bdwlan.* "$FW"/2bdwlan.t0a; do
		[ -f "$f" ] && add "ROOT/private/var/local/fw/modem/$(basename "$f" | tr 'A-Z' 'a-z')" "$f"
	done
	for p in modemst1 modemst2 fsg fsc; do add "ROOT/private/var/local/fw/rmtfs/$p.img" "$B/dumps/lun5/$p.bin"; done
	for f in apps.mbn aop.mbn tz.mbn acdb.mbn hyp.mbn multi_image_qti.mbn multi_image.mbn apdp.mbn devcfg.mbn sec.elf sbl1.mbn; do
		[ -f "$S55/$f" ] || { echo "missing SDX55 image $S55/$f" >&2; exit 1; }
		add "ROOT/private/var/local/fw/sdx55m/$f" "$S55/$f"
	done
	[ -f "$S55/xbl_cfg.elf" ] || { echo "missing xbl_cfg.elf" >&2; exit 1; }
	add ROOT/private/var/local/fw/sdx55m/xbl_config.elf "$S55/xbl_cfg.elf"
	for pair in "efs1:mdm1m9kefs1" "efs2:mdm1m9kefs2" "efs3:mdm1m9kefs3"; do
		name=${pair%%:*}; src=${pair#*:}
		add "ROOT/private/var/local/fw/sdx55m/$name.img" "$B/dumps/lun5/$src.bin"
	done
	add ROOT/private/var/local/fw/sdx55m/mdmddr.img "$B/dumps/lun3/mdmddr.bin"
	if [ -f "$S55/qdsp6sw.mbn.0" ]; then
		Q0=$S55/qdsp6sw.mbn.0
	else
		[ -f "$S55/qdsp6sw.mbn" ] || { echo "missing qdsp6sw.mbn" >&2; exit 1; }
		split_qdsp "$S55/qdsp6sw.mbn" "$TMP/qdsp6sw.mbn.0" 0 $((32 * 1024 * 1024))
		Q0=$TMP/qdsp6sw.mbn.0
	fi
	[ "$(stat -f %z "$Q0")" -eq $((32 * 1024 * 1024)) ] || { echo "qdsp6sw part 1 must be exactly 32 MiB" >&2; exit 1; }
	add ROOT/private/var/local/fw/sdx55m/qdsp6sw.mbn.0 "$Q0"
fi
python3 tools/sweet-mailbox.py pack "$OUT" "${args[@]}"
SIZE=$(stat -f %z "$OUT")
printf 'hotdogg SWEETBOX part %s: %s bytes (%s)\n' "$PART" "$SIZE" "$OUT"
[ "$SIZE" -le "$LIMIT" ] || { rm -f "$OUT"; echo "box exceeds 64 MiB limit" >&2; exit 1; }
