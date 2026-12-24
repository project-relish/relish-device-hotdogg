# relish-device-hotdogg

OnePlus 7T Pro 5G McLaren (HD1925, SM8150 / 855+, 12 GB) for [Project Relish](https://github.com/project-relish/relish).

**Status (2026-12-24):** iOS 27.2 runs with touch, 90 Hz, its own Metal driver, Wi-Fi, Bluetooth, sound, hardware video,
sensors, raise and tap to wake and charging; no cellular or system sleep, cameras not tested. macOS 27.2 runs to the desktop,
docked too. The full list:
[status page](https://github.com/project-relish/ProjectRelish/blob/main/devices/hotdogg/STATUS.md).

- `macos/kexts/`: kext lists and checked kext patches for the macOS kernel; `SweetUSBPCI`.
- `macos/hotdogg-macos-boot.sh`: builds the macOS boot image (flash to `boot_b`).
- `ios/`: iOS root and extras scripts.
- `docs/`: board notes and install guide.
