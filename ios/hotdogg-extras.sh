#!/bin/bash
# Assemble hotdogg's firmware tree for the iOS 27 root (ProjectRelish/scripts/ios/mkios27root-mac.sh EXTRAS_FW=...), from this phone's
# own EDL backup and vendor firmware: nothing from another phone. Reads only; writes OUTDIR (2026-11-29).
#
#   bash ios/hotdogg-extras.sh [OUTDIR]        (default backup/hotdogg-fw; backup/ is git-ignored)
#
# Without an EDL backup: ProjectRelish/scripts/ios/mkwlanfw.sh takes the same files from the phone's rooted Android over adb.
# OUTDIR holds the phone's EFS (modemst1/2, fsg, mdm1m9kefs*: the IMEI): keep it, and every root built from it, private.
# BACKUP=   the EDL backup (default backup/edl-a12: dumps/lun3..lun5 from `edl rl dumps --genxml`, docs/hotdogg.md)
# VENDOR_FW= the vendor firmware folder with a630_sqe.fw, a640_gmu.bin, a640_zap.* (default BACKUP/super-parts/
#           vendor_a/firmware, else research/gpu/fw-hotdogg; or `adb pull /vendor/firmware` from Android)
# TFA_CNT=  the speaker amplifier's container (tfa98xx.cnt from Android's /odm or /vendor); without it, no speaker
# WLANMDSP= a different WLAN firmware than the phone's own modem image's wlanmdsp.mbn (testing only)
# Layout (what wland, rmtfs, adspd, btbridge and the GPU driver read, /var/local/fw and /usr/standalone/firmware/sweet):
#   modem/      modem.mdt + .bNN, wlanmdsp.mbn, *.jsn, bdwlan.*, 2bdwlan*.t0a (hotdogg's board file)   (modem_a)
#   modem-all/  the whole modem_a image folder (adspd takes adsp.* from here)
#   rmtfs/      modemst1.img modemst2.img fsg.img fsc.img                                            (LUN 5)
#   sdx55m/     the SDX55's images (sbl1.mbn ... qdsp6sw.mbn), xbl_config.elf, efs1-3.img, mdmddr.img, oemnvbk.img  (modem_a, LUN 3/4/5)
#   gpu/        a630_sqe.fw a640_gmu.bin a640_zap.mdt a640_zap.b00-b02                                (vendor)
#   bt/         the Bluetooth firmware                                                                (bluetooth_a)
#   tfa98xx.cnt
set -euo pipefail
cd "$(dirname "$0")/.."
S=$PWD/../ProjectRelish/scripts/ios
OUT=${1:-backup/hotdogg-fw}
B=${BACKUP:-backup/edl-a12}
D=$B/dumps
[ -d "$D/lun4" ] && [ -d "$D/lun5" ] || { echo "no EDL backup at $B (dumps/lun4, dumps/lun5)" >&2; exit 1; }
[ ! -e "$OUT" ] || { echo "$OUT exists: remove it first" >&2; exit 1; }
need() { [ -f "$1" ] || { echo "missing $1" >&2; exit 1; }; }
lc() { printf '%s' "$1" | tr 'A-Z' 'a-z'; }
cpy() { install -m 0644 "$1" "$2"; }	# cpy SRC DST

# modem_a and bluetooth_a are FAT16 partitions: extract them once (read-only on the dumps)
MF=$B/modem_a-fat/image
if [ ! -f "$MF/modem.mdt" ]; then
	need "$D/lun4/modem_a.bin"
	python3 "$S/fat16x.py" "$D/lun4/modem_a.bin" "$B/modem_a-fat" image
fi
BF=$B/bluetooth_a-fat/image
if [ ! -d "$BF" ]; then
	need "$D/lun4/bluetooth_a.bin"
	python3 "$S/fat16x.py" "$D/lun4/bluetooth_a.bin" "$B/bluetooth_a-fat" image
fi
need "$MF/modem.mdt"
need "$MF/2bdwlan.t0a"
mkdir -p "$OUT"/{modem,modem-all,rmtfs,sdx55m,gpu,bt}

# modem/ and modem-all/
for f in "$MF"/*; do
	[ -f "$f" ] || continue
	n=$(lc "$(basename "$f")")
	cpy "$f" "$OUT/modem-all/$n"
	case "$n" in
	modem.mdt|modem.b[0-9][0-9]|wlanmdsp.mbn|*.jsn|bdwlan.*|*bdwlan*.t0a) cpy "$f" "$OUT/modem/$n" ;;
	esac
done
if [ -n "${WLANMDSP:-}" ]; then
	need "$WLANMDSP"; cpy "$WLANMDSP" "$OUT/modem/wlanmdsp.mbn"; echo "WLAN firmware: $WLANMDSP (not the phone's own)"
fi

# rmtfs/: the modem's EFS partitions
for p in modemst1 modemst2 fsg fsc; do need "$D/lun5/$p.bin"; cpy "$D/lun5/$p.bin" "$OUT/rmtfs/$p.img"; done

# sdx55m/: what wland's SDX55 loader asks for (userland/wland/mdm.c), full qdsp6sw.mbn (no 64 MiB box limit here)
X55=$MF/sdx55m
for f in apps.mbn aop.mbn tz.mbn acdb.mbn hyp.mbn multi_image_qti.mbn multi_image.mbn apdp.mbn devcfg.mbn sec.elf \
	sbl1.mbn qdsp6sw.mbn; do
	need "$X55/$f"; cpy "$X55/$f" "$OUT/sdx55m/$f"
done
need "$X55/xbl_cfg.elf"; cpy "$X55/xbl_cfg.elf" "$OUT/sdx55m/xbl_config.elf"
for i in 1 2 3; do need "$D/lun5/mdm1m9kefs$i.bin"; cpy "$D/lun5/mdm1m9kefs$i.bin" "$OUT/sdx55m/efs$i.img"; done
need "$D/lun3/mdmddr.bin"; cpy "$D/lun3/mdmddr.bin" "$OUT/sdx55m/mdmddr.img"
need "$D/lun4/mdm1oemnvbktmp.bin"; cpy "$D/lun4/mdm1oemnvbktmp.bin" "$OUT/sdx55m/oemnvbk.img"	# OnePlus's own, Sahara image 99

# gpu/: hotdogg's zap shader is signed for this phone (it differs from guacamole's)
V=${VENDOR_FW:-}
if [ -z "$V" ]; then
	for v in "$B/super-parts/vendor_a/firmware" research/gpu/fw-hotdogg; do [ -f "$v/a640_zap.mdt" ] && { V=$v; break; }; done
fi
[ -n "$V" ] || { echo "no vendor firmware (a640_zap.mdt): set VENDOR_FW= (adb pull /vendor/firmware)" >&2; exit 1; }
for f in a630_sqe.fw a640_gmu.bin a640_zap.mdt a640_zap.b00 a640_zap.b01 a640_zap.b02; do need "$V/$f"; cpy "$V/$f" "$OUT/gpu/$f"; done

# bt/
for f in "$BF"/*; do [ -f "$f" ] && cpy "$f" "$OUT/bt/$(lc "$(basename "$f")")"; done
[ -f "$OUT/bt/crbtfw21.tlv" ] && [ -f "$OUT/bt/crnv21.bin" ] || echo "WARNING: no crbtfw21.tlv / crnv21.bin: no Bluetooth" >&2

# tfa98xx.cnt
if [ -n "${TFA_CNT:-}" ]; then
	need "$TFA_CNT"; cpy "$TFA_CNT" "$OUT/tfa98xx.cnt"
else
	echo "WARNING: no TFA_CNT=: the root gets no speaker (adb shell 'ls /odm/firmware /odm/etc /vendor/firmware | grep -i tfa')" >&2
fi
chmod -R go-rwx "$OUT"
echo "$OUT: $(find "$OUT" -type f | wc -l | tr -d ' ') files ($(du -sh "$OUT" | cut -f1)); private: holds the IMEI"
echo "next: bash ios/hotdogg-mkroot.sh"
