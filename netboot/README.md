# 🌐 HomeAuto Network Boot (PXE) & Diskless Kiosk

This directory provides scripts to turn any x86 / x86_64 thin client (HP T620/T630, Dell Wyse, Fujitsu Futro, Intel NUC, etc.) with a **15" Touchscreen** into a zero-maintenance, **diskless network-booted HomeAuto Kiosk**.

---

## 🏗️ Architecture

```
┌─────────────────────────────────┐         DHCP / ProxyDHCP        ┌──────────────────────────────────┐
│  Thin Client (15" Touchscreen)  │ ◄─────────────────────────────► │   Proxmox LXC / PXE Server       │
│                                 │   1. Fetches iPXE via TFTP      │   (dnsmasq + nginx)              │
│  - No internal drive required   │   2. Loads Kernel into RAM      │                                  │
│  - Boots 100% in RAM (Alpine)   │   3. Mounts apkovl & starts X11 │   - TFTP: ipxe.efi / undionly    │
│  - Auto-launches Chromium Kiosk │ ──────────────────────────────► │   - HTTP: vmlinuz, initramfs     │
└─────────────────────────────────┘   4. Connects to HomeAuto WebUI └──────────────────────────────────┘
```

---

## 📁 Files

- [`setup_pxe_server.sh`](setup_pxe_server.sh:1) — Automated installer for the PXE server (dnsmasq, nginx, TFTP, PXELINUX for Legacy BIOS, iPXE for UEFI, and Alpine Netboot assets).
- [`build_kiosk_image.sh`](build_kiosk_image.sh:1) — Builds the diskless Alpine Linux RAM overlay package (`homeauto-kiosk.apkovl.tar.gz`).
- [`kiosk_boot.sh`](kiosk_boot.sh:1) — Client-side runtime script loaded inside RAM on boot. Initializes sound, display, touchscreen drivers, and supervises Chromium in fullscreen kiosk mode.
- [`install_to_usb.sh`](install_to_usb.sh:1) — Installs the complete standalone bootable Kiosk OS onto an attached USB drive/disk (can be launched via PXE boot menu or command line).

---

## 🚀 Quick Start (PXE Server Setup)

Run the server setup script on your Proxmox host, dedicated LXC container, or Debian/Ubuntu server:

```bash
chmod +x netboot/*.sh
sudo ./netboot/setup_pxe_server.sh http://<HOMEAUTO_SERVER_IP>:80
```

### DHCP Modes:
1. **ProxyDHCP (Recommended)**: Coexists with your existing home router (ASUS, Fritz!Box, TP-Link, ISP router). No router DHCP modifications needed!
2. **TFTP Only**: Use if you manage DHCP options on your router (pfSense, OPNsense, UniFi, OpenWrt, MikroTik).
3. **Full DHCP**: Standalone DHCP server for isolated or dedicated kiosk networks.

---

## 💾 Installing via PXE onto a USB Drive / Local Disk

If you plug a USB flash drive or USB SSD into the thin client and boot over PXE:

1. When the iPXE boot menu appears, choose:
   ```
   2. 💾 Install Kiosk to USB Storage / Disk
   ```
2. The installer will auto-detect the USB storage drive (or prompt you to confirm the drive), partition it (FAT32 EFI + ext4 RootFS), install the Linux kernel, display drivers, and Chromium kiosk with your HomeAuto server URL.
3. Once completed, you can set the thin client to boot from the USB drive without needing PXE on every boot!

---

## 🖥️ Thin Client Boot Compatibility (Legacy BIOS & UEFI)

The netboot server supports both boot modes out of the box:

- **Legacy BIOS (Realtek / Intel PXE ROMs)**: Uses **PXELINUX** (`pxelinux.0`). It boots directly using the BIOS network stack without secondary DHCP requests, avoiding Realtek UNDI firmware driver conflicts.
- **UEFI Mode (x86_64)**: Uses **iPXE** (`ipxe.efi`) with 64-bit UEFI network drivers.

### Setup in BIOS:
1. Power on the thin client and press `F12`, `F10`, `Del`, or `F2` to enter BIOS setup.
2. Under **Boot Options**:
   - Enable **Network Boot / PXE Boot** (either Legacy or UEFI mode works).
   - Move **Network Boot / IPv4 PXE** to the top of the boot order.
3. Connect the thin client via Ethernet and power on.

---

## 🛠️ Touchscreen Calibration & Customization

If your 15" touchscreen requires rotation or coordinate calibration:

1. Edit [`build_kiosk_image.sh`](build_kiosk_image.sh:1) or update `/etc/homeauto-kiosk.conf` in the overlay:
   ```bash
   TOUCHSCREEN_TRANSFORMATION="0 -1 1 1 0 0 0 0 1"  # 90 degrees clockwise rotation
   ```
2. Re-run `./netboot/build_kiosk_image.sh /var/www/html/alpine http://<HOMEAUTO_SERVER_IP>:80`.
3. Reboot the thin client.
