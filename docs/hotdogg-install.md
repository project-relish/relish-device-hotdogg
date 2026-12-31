# Installing iOS 27.2 on a OnePlus 7T Pro 5G McLaren (hotdogg)

How to get a HD1925 to the iOS home screen with Wi-Fi, sound and the GPU, as on the maintainer's phone on
2026-11-29. This is a hobby port for experimenting on your own device: read the whole page first, and keep
your EDL backup somewhere safe, because it is the only way back.

## What works (2026-12-24, on the maintainer's HD1925)

| Works | Not yet |
|---|---|
| Boot to the lock and home screen (Setup skipped), touch, display, brightness | Cellular (the SDX55 can run its own firmware, but nothing talks to it yet) |
| Wi-Fi: scan, join from Settings, DHCP; SSH over Wi-Fi | Android from the boot menu (ends in QUALCOMM CrashDump) |
| Metal (NativeAdrenoMetal on the Adreno 640), speaker audio, haptics, charging, Battery Health, Bluetooth, mute switch | Cameras untested |
| Hardware video (H.264, HEVC), rotation, compass, level, raise and tap to wake | System sleep (the screen turns off, the phone does not suspend) |

iOS boots with `fastboot boot` from a computer every time: nothing replaces the phone's own boot partitions,
and Android 12 stays on slot a.

## What you need

- A OnePlus 7T Pro 5G McLaren (HD1925, 12 GB / 256 GB), a USB cable that carries data, and a Mac (the root
  image is built with `hdiutil` and needs `sudo`).
- `adb` and `fastboot` (Android platform tools), Python 3.12 (Homebrew), and bkerler's
  [edl](https://github.com/bkerler/edl) 3.62 in its own venv one folder above this repository (`../edl-venv`).
  In edl's `Library/Connection/seriallib.py`, change `termios: ModuleType | None = None` to `termios = None`.
- The Firehose loader `prog_firehose_ddr.elf` (not `_lite`) from the OnePlus MSM package
  `hotdogg_13_O.01_211012.ops`, decrypted with bkerler's `oppo_decrypt` (`opscrypto.py decrypt`).
- This repository, built: `sh userland/build.sh` (userland), `BOARD=hotdogg shim/build.sh` (the boot menu).
- Things this repository cannot ship (Apple's or built elsewhere), each described where it is made:
  - the iOS 27.2 (24B119, iPhone15,2) system tars and their arm64e-lowered overlays in `research/ios27.2`
    (ios-guacamole `NOTES.md`, "iOS 27.2 arm64e userland lowering"), plus `research/ios27.2/extras/` with the
    Procursus rootless bootstrap `bootstrap-ssh-iphoneos-arm64.tar.zst` and your `authorized_keys`
    (`tools/mkios27root-mac.sh` lists them);
  - the iOS 27 kernel with the hotdogg SDX55 PCIe code (`xnu/ios27/README.md`; Wi-Fi needs
    `xnu12377-sdx55-pcie.diff`, so a guacamole kernel boots but has no Wi-Fi);
  - the NativeAdrenoMetal bundle (UniXNU's Adreno Metal plugin, iOS 27 build).

Every command below runs on the Mac from this repository's folder unless it says otherwise:
```
cd ios-hotdogg
```

## 1. Unlock the bootloader and make a full EDL backup

1. Unlock: MSM tool (Android 10), then Developer options > OEM unlocking, then `fastboot flashing unlock`.
2. EDL mode: power the phone fully off (fastboot menu > Power off; a charging screen means it is not off),
   hold Volume Up + Volume Down and plug in the cable. `adb reboot edl` does nothing on stock OxygenOS.
3. Back up every partition except userdata and super, then super (about 17 GB in all):
```
mkdir -p backup/edl-a12 && cp /path/to/prog_firehose_ddr.elf backup/edl-a12/
cd backup/edl-a12
../../../edl-venv/bin/edl rl dumps --skip=userdata,super --genxml --memory=ufs --loader=prog_firehose_ddr.elf
../../../edl-venv/bin/edl r super super.img --memory=ufs --loader=prog_firehose_ddr.elf
cd ../..
```
`backup/` is git-ignored. It holds `persist`, `modemst1/2`, `fsg` and the SDX55's EFS, which carry your IMEI:
never share it, nor anything built from it.

## 2. Get the vendor files from Android

Back on Android 12 (unlocked), with USB debugging on:
```
mkdir -p backup/vendor-fw
adb pull /vendor/firmware/a630_sqe.fw /vendor/firmware/a640_gmu.bin backup/vendor-fw/
for f in a640_zap.mdt a640_zap.b00 a640_zap.b01 a640_zap.b02; do adb pull /vendor/firmware/$f backup/vendor-fw/; done
adb shell 'ls /odm/firmware /odm/etc /vendor/firmware 2>/dev/null | grep -i tfa'
```
Pull the speaker amplifier's `.cnt` file that the last line names (for example
`adb pull /odm/firmware/tfa98xx.cnt backup/vendor-fw/`). hotdogg's GPU zap shader is signed for this phone
and differs from the OnePlus 7 Pro's, so it has to come from yours.

## 3. Make room for iOS (repartition LUN 0)

This shrinks `userdata` to 59 GiB and adds `ios27` (80 GiB) and `macos` (80 GiB) in the space freed; Android's
data is wiped. It writes the partition table, so check every number it prints before writing.

1. EDL mode as in step 1, then read the two GPT copies:
```
cd backup/edl-a12
../../../edl-venv/bin/edl rs 0 6 lun0-head.bin --lun=0 --memory=ufs --loader=prog_firehose_ddr.elf
../../../edl-venv/bin/edl rs 61409275 5 lun0-tail.bin --lun=0 --memory=ufs --loader=prog_firehose_ddr.elf
python3 ../../tools/gpt-split-userdata.py lun0-head.bin lun0-tail.bin gpt-new
```
   The script prints the new layout and the LBA for the tail; on the 256 GB HD1925 that is 61409275. If it
   prints another number, use that one below and in `rs` above.
2. Write the new tables and read them back:
```
../../../edl-venv/bin/edl ws 0 gpt-new-head.bin --lun=0 --memory=ufs --loader=prog_firehose_ddr.elf
../../../edl-venv/bin/edl ws 61409275 gpt-new-tail.bin --lun=0 --memory=ufs --loader=prog_firehose_ddr.elf
../../../edl-venv/bin/edl rs 0 6 check-head.bin --lun=0 --memory=ufs --loader=prog_firehose_ddr.elf
cmp gpt-new-head.bin check-head.bin && echo head-ok
cd ../..
```
3. Boot to the bootloader (hold Power + Volume Down), then format the smaller userdata and check the new partitions:
```
fastboot -w
fastboot getvar partition-size:ios27
fastboot getvar partition-size:macos
```

## 4. Build the root image

```
TFA_CNT=backup/vendor-fw/tfa98xx.cnt VENDOR_FW=backup/vendor-fw bash ios/hotdogg-mkroot.sh
```
It first assembles hotdogg's firmware tree from your backup (`ios/hotdogg-extras.sh`, into `backup/hotdogg-fw`):
the modem and WLAN firmware with hotdogg's board file `2bdwlan.t0a`, the SDX55's images, the modem EFS, the GPU
firmware, Bluetooth's and the speaker file. Then `tools/mkios27root-mac.sh` builds an 80 GiB HFS+ root with
everything this phone needs: the Metal bundle, the CoreAnimation and network settings, the boot jobs (wland,
displayd, Bluetooth, audio, `sweet-mgfix` for the 828x1792 layout), SSH and `rebootbl`. The result is
`research/ios27.2/ios27-root-hotdogg.simg`. `RESEARCH=` and `METAL_BUNDLE=` point it at those inputs if they are
elsewhere.

## 5. Build the boot image

```
PCIE1=1 KERNEL=/path/to/kernel.development.sweet tools/hotdogg-mkboot.sh shim/out/hotdogg-ios27.img
```
`PCIE1=1` turns on the SDX55 bring-up that Wi-Fi needs. The image wraps the shim, the kernel and an ADT made
for this phone (`tools/mkadt.py --hotdogg`) in your own stock `boot_a` from the backup.

## 6. Flash the root and boot

Bootloader (Power + Volume Down), then:
```
fastboot flash -S 512M ios27 research/ios27.2/ios27-root-hotdogg.simg
fastboot boot shim/out/hotdogg-ios27.img
```
Pick iOS in the menu. On a fresh root:
- The first boot with Metal compiles shaders: up to 3 minutes on the Apple logo. Later boots are quick.
- Reboot once after the first boot: `sweet-mgfix` sets the 828x1792 layout values (one battery percentage, the
  right status bar) and Bluetooth's chip type on the first boot, and apps read them at launch.
- Wi-Fi: Settings > Wi-Fi, join your network. Then `ssh root@PHONE_IP` (password `alpine`, or your key).
- Back to the bootloader from iOS: `rebootbl` in a shell on the phone, or `ssh root@PHONE_IP /var/local/bin/rebootbl`
  from the Mac.

Every later boot is the same `fastboot boot shim/out/hotdogg-ios27.img`.

## If it stops on the logo

The kernel keeps its log in a ring at the end of `ios27`. Read it over EDL (step 1's key combination) and decode
it:
```
../edl-venv/bin/edl rs 40431359 1025 backup/hotdogg-klog.bin --lun=0 --memory=ufs --loader=backup/edl-a12/prog_firehose_ddr.elf
python3 tools/sweet-log.py backup/hotdogg-klog.bin backup/hotdogg-klog.txt
../edl-venv/bin/edl reset --loader=backup/edl-a12/prog_firehose_ddr.elf
```
40431359 is the ring's first block for the layout of step 3. A boot image built with `MTL=0` draws without
Metal and gets past a GPU problem. `CONSOLE=1` puts the boot log on the screen.

## Undo

Android 12 is untouched on slot a: choose it from the bootloader. To remove iOS completely, write the
original tables you read in step 3 (`backup/edl-a12/lun0-head.bin` at LBA 0, `lun0-tail.bin` at the tail LBA)
back with `edl ws`, then `fastboot -w`.

More on the hardware differences and how each part was brought up: [`hotdogg.md`](hotdogg.md).
