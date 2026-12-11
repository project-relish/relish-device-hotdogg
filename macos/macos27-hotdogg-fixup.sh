#!/bin/bash
# 2026-12-08: fix the built macOS 27 root (the .sparseimage mkmacos27root-mac.sh keeps) without a full rebuild, then
# re-extract the APFS container and write the userdata sparse image for the hotdogg root file.
#
#   MAC_USER=name MAC_PASS=password [WIFI_SSID=ssid WIFI_PSK=key] bash tools/macos27-hotdogg-fixup.sh MAP OUT.simg
#
# MAP: the root file's extent map (outputs/macos.img.map). OUT_DIR (default /Volumes/External/macos27) and ROOT_NAME
# (default macos27-root) as in mkmacos27root-mac.sh; EXTRAS_FW (default backup/hotdogg-fw of the main checkout).
# Fixes:
#   1. /private/var/local/fw/sdx55m: wland loads the SDX55 before WLAN (else WLFW CAP error 119: no Wi-Fi)
#   2. /private/var/db/.AppleSetupDone: no Setup Assistant (it waits on mobileactivation, which crashes: white screen)
#   3. a local admin user (UID 501) logged in automatically (no keyboard at a login window on the phone)
set -euo pipefail
MAP=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
OUT=$2
: "${MAC_USER:?set MAC_USER}" "${MAC_PASS:?set MAC_PASS}"
# refuse the example values from the instructions
for v in "$MAC_PASS" "${WIFI_SSID:-}" "${WIFI_PSK:-}"; do
	case "$v" in yourpassword|YourNetwork|wifipassword) echo "placeholder value '$v': put in your own" >&2; exit 1;; esac
done
TOOLS=$(cd "$(dirname "$0")" && pwd)
MAIN=$(cd "$TOOLS/../../.." && pwd)	# work/macos27-wt/tools -> the ios-hotdogg checkout
D=${OUT_DIR:-/Volumes/External/macos27}
NAME=$D/${ROOT_NAME:-macos27-root}
FW=${EXTRAS_FW:-$MAIN/backup/hotdogg-fw}
[ -f "$NAME.sparseimage" ] || { echo "no $NAME.sparseimage" >&2; exit 1; }
[ -d "$FW/sdx55m" ] || { echo "no $FW/sdx55m" >&2; exit 1; }
[ -f "$MAP" ] || { echo "no map $MAP" >&2; exit 1; }

R=$(mktemp -d /tmp/macroot.XXXXXX)
hdiutil attach -owners on -nobrowse -mountpoint "$R" "$NAME.sparseimage"
trap 'hdiutil detach "$R" >/dev/null 2>&1 || true' EXIT
sudo test -d "$R/System/Library/CoreServices" || { echo "$R does not look like the macOS root" >&2; exit 1; }

if [ -n "${WIFI_SSID:-}" ]; then
	echo "== Wi-Fi: $WIFI_SSID"
	# wland's own join on macOS (no wifid): ssid= then psk= (userland/wland/wland.c read_conf)
	printf 'ssid=%s\npsk=%s\n' "$WIFI_SSID" "${WIFI_PSK:-}" > /tmp/wlan.conf.$$
	sudo install -o 0 -g 0 -m 0600 /tmp/wlan.conf.$$ "$R/private/var/local/wlan.conf"
	rm -f /tmp/wlan.conf.$$
fi

echo "== 1. SDX55 firmware"
sudo install -d -o 0 -g 0 -m 0755 "$R/private/var/local/fw"
sudo rm -rf "$R/private/var/local/fw/sdx55m"
sudo cp -R "$FW/sdx55m" "$R/private/var/local/fw/sdx55m"
sudo chown -R 0:0 "$R/private/var/local/fw/sdx55m"
sudo du -sh "$R/private/var/local/fw/sdx55m"

echo "== 2. setup done"
sudo install -d -o 0 -g 0 -m 0755 "$R/private/var/db"
sudo touch "$R/private/var/db/.AppleSetupDone"
sudo chown 0:0 "$R/private/var/db/.AppleSetupDone"

echo "== 3. user $MAC_USER (501, admin, auto-login)"
DS="$R/private/var/db/dslocal/nodes/Default"
sudo test -d "$DS/users" || { echo "no $DS/users" >&2; exit 1; }
U=/Local/Target/Users/$MAC_USER
dsc() { sudo dscl -f "$DS" localonly "$@"; }
if sudo test -f "$DS/users/$MAC_USER.plist"; then
	echo "user exists: updating the password only"
else
	dsc -create "$U"
	dsc -create "$U" UniqueID 501
	dsc -create "$U" PrimaryGroupID 20
	dsc -create "$U" UserShell /bin/zsh
	dsc -create "$U" RealName "$MAC_USER"
	dsc -create "$U" NFSHomeDirectory "/Users/$MAC_USER"
	dsc -create "$U" GeneratedUID "$(uuidgen)"
	dsc -append /Local/Target/Groups/admin GroupMembership "$MAC_USER"
fi
dsc -passwd "$U" "$MAC_PASS"
sudo plutil -p "$DS/users/$MAC_USER.plist" | grep -E '"(name|uid|home|ShadowHashData)"' | cut -c1-80
# home from the user template
H="$R/Users/$MAC_USER"
if ! sudo test -d "$H"; then
	sudo install -d -m 0755 "$R/Users"
	T="$R/System/Library/User Template/Non_localized"
	if sudo test -d "$T"; then sudo ditto "$T" "$H"; else sudo install -d "$H"; fi
	sudo chown -R 501:20 "$H"
	sudo chmod 0750 "$H"
fi
# 2026-12-08: no per-user setup screens at first login (the analytics one hung; killing Setup Assistant logged out)
SA="$H/Library/Preferences/com.apple.SetupAssistant"
sudo install -d -o 501 -g 20 -m 0700 "$H/Library" "$H/Library/Preferences"
for k in DidSeeCloudSetup DidSeeiCloudLoginForStorageServices DidSeeSiriSetup DidSeeTouchIDSetup DidSeeScreenTime \
	DidSeeAppearanceSetup DidSeePrivacy DidSeeAccessibility DidSeeApplePaySetup DidSeeTrueTone DidSeeActivationLock \
	DidSeeSyncSetup DidSeeSyncSetup2 DidSeeLockdownMode DidSeeIntelligence DidSeeTermsOfAddress DidSeeAvatarSetup \
	DidSeeWalletSetup DidSeeAppStore DidSeeFileVault DidSeeTOS SkipFirstLoginOptimization; do
	sudo defaults write "$SA" $k -bool true
done
sudo defaults write "$SA" LastSeenCloudProductVersion -string 27.2
sudo defaults write "$SA" LastSeenBuddyBuildVersion -string 26B123
sudo defaults write "$SA" LastPrivacyBundleVersion -string 9999
sudo defaults write "$SA" GestureMovieSeen -string none
sudo chown 501:20 "$SA.plist"
# auto-login: loginwindow autoLoginUser + /etc/kcpassword (password XOR the kcpassword key, padded to 12 bytes)
sudo defaults write "$R/Library/Preferences/com.apple.loginwindow" autoLoginUser "$MAC_USER"
sudo chown 0:80 "$R/Library/Preferences/com.apple.loginwindow.plist"
sudo chmod 0644 "$R/Library/Preferences/com.apple.loginwindow.plist"
python3 - "$MAC_PASS" > /tmp/kcpassword.$$ <<'EOF'
import sys
k = [0x7D, 0x89, 0x52, 0x23, 0xD2, 0xBC, 0xDD, 0xEA, 0xA3, 0xB9, 0x1F]
p = bytearray(sys.argv[1].encode()) + b'\0'
p += bytes(-len(p) % 12)
sys.stdout.buffer.write(bytes(b ^ k[i % len(k)] for i, b in enumerate(p)))
EOF
sudo install -o 0 -g 0 -m 0600 /tmp/kcpassword.$$ "$R/private/etc/kcpassword"
rm -f /tmp/kcpassword.$$

echo "== shared cache .01 (codesign) and analytics: tools/macos27-extras.sh steps"
DSC01=${DSC01:-$MAIN/../ios-sweet-latest/outputs/dsc.01.ls-linkbinding}
DSC01_SHA=418833088b0091f5945d54aadd35222eba7b9c10b564a3d65dde4ea7f888641c
[ "$(shasum -a 256 "$DSC01" | cut -d' ' -f1)" = "$DSC01_SHA" ] || { echo "missing or wrong $DSC01" >&2; exit 1; }
for d in "$R/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld" "$R/System/Library/dyld" "$R/System/Cryptexes/OS/System/Library/dyld"; do
	f="$d/dyld_shared_cache_arm64e.01"
	sudo test -f "$f" || continue
	cur=$(sudo shasum -a 256 "$f" | cut -d' ' -f1)
	case $cur in
	$DSC01_SHA) echo "$f: already patched";;
	76860d29a3bf679b9015909d588ee6906bb100525c9992d3ddd53bbc8ee38af7|058aca5b552180f523016110f8b178e0e71f7baaf400bab15bcf510ac0227eec)
		sudo cp "$DSC01" "$f.new" && sudo mv "$f.new" "$f" && echo "$f: patched .01 installed";;
	*) echo "$f: unknown cache $cur, left alone" >&2;;
	esac
done
DMH="$R/Library/Application Support/CrashReporter/DiagnosticMessagesHistory.plist"
sudo install -d -m 0755 "$(dirname "$DMH")"
sudo defaults write "$DMH" AutoSubmit -bool false
sudo defaults write "$DMH" AutoSubmitVersion -int 4
sudo defaults write "$DMH" ThirdPartyDataSubmit -bool false
sudo defaults write "$DMH" ThirdPartyDataSubmitVersion -int 4
sudo chmod 0644 "$DMH"

df -h "$R"
hdiutil detach "$R"
trap - EXIT

echo "== container"
dev=$(hdiutil attach -nomount -noverify "$NAME.sparseimage" | awk '/Apple_APFS/ {print $1; exit}')
[ -n "$dev" ] || { echo "no Apple_APFS partition in $NAME.sparseimage" >&2; exit 1; }
trap 'hdiutil detach "${dev%s*}" >/dev/null 2>&1 || true' EXIT
sudo python3 "$TOOLS/apfs-container-extract.py" "/dev/r${dev#/dev/}" "$NAME.apfs"
sudo chown "$(id -u):$(id -g)" "$NAME.apfs"
hdiutil detach "${dev%s*}"
trap - EXIT
ls -ls "$NAME.apfs"

echo "== userdata sparse image"
python3 "$MAIN/tools/rootfile-simg.py" "$MAP" "$NAME.apfs" "$OUT"
ls -l "$OUT"
