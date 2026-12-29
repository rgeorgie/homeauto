#!/bin/sh
set -e

# ==========================================================
# HomeAuto USB Installer (Runs via PXE Netboot or Local CLI)
# Installs HomeAuto Kiosk OS onto a detected USB storage drive
# ==========================================================

CONFIG_FILE="/etc/homeauto-kiosk.conf"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck source=/dev/null
  . "$CONFIG_FILE"
fi

HOMEAUTO_SERVER="${HOMEAUTO_SERVER:-http://127.0.0.1:80}"

echo "=========================================================="
echo "💾 HomeAuto USB Kiosk Installer"
echo "Target HomeAuto Server: ${HOMEAUTO_SERVER}"
echo "=========================================================="

# 1. Discover disks (USB drives and internal SATA / mSATA / NVMe / eMMC drives)
echo "Scanning for disks..."

# The diskless netboot image does not autoload USB storage drivers, so load them
# explicitly and trigger a device rescan before looking for drives.
for mod in xhci_pci ehci_pci ohci_pci uhci_hcd usb_storage uas sd_mod; do
  modprobe "$mod" 2>/dev/null || true
done
if command -v udevadm >/dev/null 2>&1; then
  udevadm trigger 2>/dev/null || true
  udevadm settle --timeout=10 2>/dev/null || true
elif command -v mdev >/dev/null 2>&1; then
  mdev -s 2>/dev/null || true
fi

# Each entry: /dev/name:model:size:TYPE  (TYPE = USB or INTERNAL)
scan_usb() {
  USB_DEVICES=""
  for dev in /sys/block/sd* /sys/block/nvme*n1 /sys/block/mmcblk[0-9]; do
    [ -e "$dev" ] || continue
    DEV_NAME=$(basename "$dev")
    DEV_PATH="/dev/$DEV_NAME"

    # USB bus or removable media = external drive; anything else (SATA/mSATA/NVMe/eMMC) = internal
    DEV_TYPE="INTERNAL"
    if readlink -f "$dev" | grep -qi 'usb'; then
      DEV_TYPE="USB"
    elif [ -f "$dev/removable" ] && [ "$(cat "$dev/removable")" = "1" ]; then
      DEV_TYPE="USB"
    fi

    SIZE_SECTORS=$(cat "$dev/size" 2>/dev/null || echo 0)
    SIZE_GB=$((SIZE_SECTORS / 2097152))
    MODEL=$(cat "$dev/device/model" 2>/dev/null | tr -s ' ' || echo "Disk")
    if [ "$SIZE_GB" -ge 1 ]; then
      USB_DEVICES="${USB_DEVICES}${DEV_PATH}:${MODEL}:${SIZE_GB}GB:${DEV_TYPE}\n"
    fi
  done
}

# Drives can take several seconds to enumerate; retry before giving up
TRIES=0
scan_usb
while [ -z "$USB_DEVICES" ] && [ "$TRIES" -lt 10 ]; do
  TRIES=$((TRIES + 1))
  sleep 1
  scan_usb
done
# Internal drives show up at once; give USB drives a moment, then rescan
sleep 3
scan_usb

if [ -z "$USB_DEVICES" ]; then
  echo ""
  echo "❌ No disks (>= 1GB) were detected."
  echo "--- Diagnostics (send this output if the problem persists) ---"
  echo "Kernel: $(uname -r)"
  echo "Block devices: $(ls /sys/block 2>/dev/null | tr '\n' ' ')"
  echo "USB devices:   $(ls /sys/bus/usb/devices 2>/dev/null | tr '\n' ' ')"
  echo "Loaded USB/SCSI modules:"
  lsmod 2>/dev/null | grep -Ei 'usb|uas|sd_mod|scsi|hci' || echo "  (none)"
  echo "Modules dir: $(ls -d /lib/modules/"$(uname -r)" 2>&1)"
  echo "Recent kernel messages (usb/scsi/sd):"
  dmesg 2>/dev/null | grep -Ei 'usb|scsi|sd[a-z]' | tail -15
  echo "---------------------------------------------------------------"
  echo "Please connect a drive and run: install_to_usb"
  exit 1
fi

echo ""
echo "Detected disks:"
echo "----------------------------------------------------------"
printf "%b" "$USB_DEVICES" | awk -F: '{ printf "%2d) %-12s %-28s %8s  [%s]\n", NR, $1, $2, $3, $4 }'
echo "----------------------------------------------------------"
echo "INTERNAL = built-in drive (SATA / mSATA / NVMe / eMMC), USB = external drive."

# Select Target Device
CHOSEN_DEV=""
CHOSEN_TYPE=""
while [ -z "$CHOSEN_DEV" ]; do
  read -r -p "Select the number of the disk to install onto: " sel
  case "$sel" in
    ""|*[!0-9]*) echo "Enter a number from the list." ;;
    *)
      LINE=$(printf "%b" "$USB_DEVICES" | sed -n "${sel}p")
      if [ -n "$LINE" ]; then
        CHOSEN_DEV=$(echo "$LINE" | cut -d: -f1)
        CHOSEN_TYPE=$(echo "$LINE" | cut -d: -f4)
      else
        echo "Enter a number from the list."
      fi
      ;;
  esac
done

if [ ! -b "$CHOSEN_DEV" ]; then
  echo "❌ Error: $CHOSEN_DEV is not a valid block device."
  exit 1
fi

echo ""
echo "Current contents of ${CHOSEN_DEV}:"
blkid 2>/dev/null | grep "^${CHOSEN_DEV}" | sed 's/^/  /' || true
echo ""
echo "⚠️  WARNING: ALL DATA ON ${CHOSEN_DEV} WILL BE COMPLETELY ERASED!"
if [ "$CHOSEN_TYPE" = "INTERNAL" ]; then
  echo "This is an INTERNAL drive: any operating system on it (for example Ubuntu) will be destroyed."
  read -r -p "Type the device name (${CHOSEN_DEV}) to confirm: " confirm
  if [ "$confirm" != "$CHOSEN_DEV" ]; then
    echo "Installation aborted."
    exit 0
  fi
else
  echo "Target: ${CHOSEN_DEV}"
  read -r -p "Are you sure you want to proceed? (yes/no): " confirm
  if [ "$confirm" != "yes" ] && [ "$confirm" != "y" ]; then
    echo "Installation aborted."
    exit 0
  fi
fi

# Wi-Fi Setup Prompt
echo ""
echo "----------------------------------------------------------"
echo "📶 Wi-Fi Configuration"
echo "----------------------------------------------------------"
read -r -p "Do you want to configure Wi-Fi on this kiosk? [y/N]: " configure_wifi
WIFI_SSID=""
WIFI_PASS=""

# Finds the first wireless interface (sets WIFI_IFACE)
detect_wifi_iface() {
  WIFI_IFACE=""
  for n in /sys/class/net/*; do
    if [ -d "$n/wireless" ]; then
      WIFI_IFACE=$(basename "$n")
      break
    fi
  done
}

# Scans for networks, strongest first, one SSID per line (sets NETWORKS). Returns 1 if none found.
scan_wifi_networks() {
  detect_wifi_iface
  if [ -z "$WIFI_IFACE" ]; then
    # Many USB adapters need a firmware package that the netboot image does not ship
    echo "No Wi-Fi adapter ready; trying to install adapter firmware..."
    apk add --no-cache iw linux-firmware-mediatek >/dev/null 2>&1 || true
    modprobe -r mt7601u 2>/dev/null || true
    modprobe mt7601u 2>/dev/null || true
    sleep 3
    detect_wifi_iface
  fi
  [ -n "$WIFI_IFACE" ] || return 1

  ip link set "$WIFI_IFACE" up 2>/dev/null || true
  NETWORKS=""
  scan_tries=0
  while [ -z "$NETWORKS" ] && [ "$scan_tries" -lt 3 ]; do
    NETWORKS=$(iw dev "$WIFI_IFACE" scan 2>/dev/null | awk '
      /^BSS /      { sig = "" }
      /signal:/    { sig = $2 }
      /^[ \t]+SSID: / { s = $0; sub(/^[ \t]+SSID: /, "", s); if (s != "") print sig "\t" s }
    ' | sort -rn | awk -F'\t' '!seen[$2]++ { print $2 }')
    scan_tries=$((scan_tries + 1))
    [ -n "$NETWORKS" ] || sleep 2
  done
  [ -n "$NETWORKS" ]
}

case "$configure_wifi" in
  [Yy]*)
    echo ""
    echo "Scanning for Wi-Fi networks..."
    while :; do
      if scan_wifi_networks; then
        echo ""
        echo "Available Wi-Fi networks (strongest first):"
        printf "%s\n" "$NETWORKS" | nl -w2 -s') '
        echo ""
        read -r -p "Select a number, [r] to rescan, or [m] to type the name manually: " choice
        case "$choice" in
          r|R) echo "Rescanning..."; continue ;;
          m|M) read -r -p "Enter Wi-Fi SSID (Network Name): " WIFI_SSID ;;
          ""|*[!0-9]*) echo "Invalid choice."; continue ;;
          *)
            WIFI_SSID=$(printf "%s\n" "$NETWORKS" | sed -n "${choice}p")
            if [ -z "$WIFI_SSID" ]; then
              echo "Invalid choice."
              continue
            fi
            ;;
        esac
      else
        echo "No Wi-Fi networks found (adapter missing or no networks in range)."
        read -r -p "Enter Wi-Fi SSID manually (leave empty to skip): " WIFI_SSID
      fi
      break
    done
    if [ -n "$WIFI_SSID" ]; then
      read -r -p "Enter Wi-Fi Password for \"${WIFI_SSID}\" (shown as you type): " WIFI_PASS
    fi
    ;;
esac

# Root password (for the tty2 console login and SSH on the installed kiosk)
echo ""
echo "----------------------------------------------------------"
echo "🔑 Root Password"
echo "----------------------------------------------------------"
ROOT_PASS=""
while [ -z "$ROOT_PASS" ]; do
  read -r -p "Set a root password for this kiosk (shown as you type): " ROOT_PASS
done

# 2. Install Required Partition & Filesystem Tools if missing
echo "==> Ensuring partition and filesystem utilities are installed..."
apk add --no-cache e2fsprogs dosfstools parted util-linux grub-efi grub-bios sfdisk >/dev/null 2>&1 || true

# 3. Unmount existing partitions on target device
echo "==> Unmounting existing partitions on ${CHOSEN_DEV}..."
for part in "${CHOSEN_DEV}"* [0-9]; do
  if [ -b "$part" ]; then
    umount "$part" 2>/dev/null || true
  fi
done

# 4. Partition Target Device (GPT: 1MB BIOS boot + 256MB ESP + Remaining Root)
# The BIOS boot partition is where GRUB embeds itself for legacy BIOS boot on a GPT disk.
echo "==> Wiping ${CHOSEN_DEV} (old partition tables, filesystems and bootloaders)..."
wipefs -a -f "${CHOSEN_DEV}" >/dev/null 2>&1 || true
# First 300 MiB covers every old partition start (BIOS boot, EFI, old root superblocks)
dd if=/dev/zero of="${CHOSEN_DEV}" bs=1M count=300 status=none conv=fsync
# Last 10 MiB holds the backup GPT header of any earlier install
DEV_SECTORS=$(blockdev --getsz "${CHOSEN_DEV}" 2>/dev/null || echo 0)
if [ "$DEV_SECTORS" -gt 40960 ]; then
  dd if=/dev/zero of="${CHOSEN_DEV}" bs=512 seek=$((DEV_SECTORS - 20480)) count=20480 status=none conv=fsync
fi

echo "==> Creating partition table on ${CHOSEN_DEV}..."

parted -s "${CHOSEN_DEV}" mklabel gpt
parted -s "${CHOSEN_DEV}" mkpart '"BIOS"' 1MiB 2MiB
parted -s "${CHOSEN_DEV}" set 1 bios_grub on
parted -s "${CHOSEN_DEV}" mkpart '"ESP"' fat32 2MiB 258MiB
parted -s "${CHOSEN_DEV}" set 2 esp on
parted -s "${CHOSEN_DEV}" set 2 boot on
parted -s "${CHOSEN_DEV}" mkpart '"root"' ext4 258MiB 100%

# Refresh partition table
partprobe "${CHOSEN_DEV}" 2>/dev/null || true
sleep 2

# Determine partition paths (handles both /dev/sda1 and /dev/nvme0n1p1)
if [ -b "${CHOSEN_DEV}p3" ]; then
  PART_BOOT="${CHOSEN_DEV}p2"
  PART_ROOT="${CHOSEN_DEV}p3"
elif [ -b "${CHOSEN_DEV}3" ]; then
  PART_BOOT="${CHOSEN_DEV}2"
  PART_ROOT="${CHOSEN_DEV}3"
else
  echo "❌ Error: Partitions not found after creation."
  exit 1
fi

# 5. Format Partitions
echo "==> Formatting ${PART_BOOT} as FAT32 (EFI)..."
mkfs.vfat -F32 -n "EFI-BOOT" "${PART_BOOT}"

echo "==> Formatting ${PART_ROOT} as ext4 (RootFS)..."
mkfs.ext4 -F -L "homeauto-root" "${PART_ROOT}"

# 6. Mount Target Root
TARGET_MNT="/mnt/usb-target"
mkdir -p "$TARGET_MNT"
mount "${PART_ROOT}" "$TARGET_MNT"
mkdir -p "$TARGET_MNT/boot/efi"
mount "${PART_BOOT}" "$TARGET_MNT/boot/efi"

# 7. Install Alpine Linux Base & Kiosk Packages
echo "==> Installing Alpine Linux Base and Kiosk packages onto USB..."
mkdir -p "$TARGET_MNT/etc/apk"
# Plain http: HTTPS needs a correct clock, which a diskless thin client often lacks (apk still verifies package signatures)
cat << 'EOF' > "$TARGET_MNT/etc/apk/repositories"
http://dl-cdn.alpinelinux.org/alpine/v3.20/main
http://dl-cdn.alpinelinux.org/alpine/v3.20/community
EOF
# apk --root only trusts the signing keys found inside the target root; without them the
# package index is rejected as untrusted and every package shows up as "no such package"
cp -a /etc/apk/keys "$TARGET_MNT/etc/apk/"

if ! apk --root "$TARGET_MNT" --initdb --update-cache add \
  alpine-base \
  linux-lts \
  grub-efi \
  grub-bios \
  xorg-server \
  xf86-video-intel \
  xf86-video-modesetting \
  xf86-video-fbdev \
  xf86-video-vesa \
  xf86-video-amdgpu \
  xf86-video-ati \
  xf86-input-libinput \
  xf86-input-evdev \
  xinit \
  xrandr \
  xset \
  xinput \
  chromium \
  unclutter-xfixes \
  font-noto \
  font-dejavu \
  eudev \
  eudev-libs \
  dbus \
  alsa-utils \
  alsa-lib \
  dhcpcd \
  wpa_supplicant \
  wireless-tools \
  iw \
  curl \
  ca-certificates \
  jq \
  openssh \
  tzdata
then
  echo ""
  echo "❌ Package installation failed (see the apk errors above)."
  echo "--- Network diagnostics ---"
  echo "Date: $(date)"
  ip -4 addr show 2>/dev/null | grep -E 'inet |^[0-9]+:'
  ip route 2>/dev/null
  echo "DNS: $(cat /etc/resolv.conf 2>/dev/null | tr '\n' ' ')"
  echo "---------------------------"
  exit 1
fi

# Firmware for common thin-client hardware (Ethernet, GPUs, USB Wi-Fi). Optional: a missing package must not abort the install.
for fw in linux-firmware-rtl_nic linux-firmware-i915 linux-firmware-amdgpu linux-firmware-radeon linux-firmware-mediatek; do
  apk --root "$TARGET_MNT" add "$fw" || echo "⚠️  Could not install $fw (continuing)"
done

# 8. Configure fstab
ROOT_UUID=$(blkid -s UUID -o value "${PART_ROOT}" 2>/dev/null || echo "")
BOOT_UUID=$(blkid -s UUID -o value "${PART_BOOT}" 2>/dev/null || echo "")

cat << EOF > "$TARGET_MNT/etc/fstab"
UUID=${ROOT_UUID}  /          ext4    defaults,noatime,errors=remount-ro 0 1
UUID=${BOOT_UUID}  /boot/efi  vfat    defaults                           0 2
EOF

# 9. Configure Network & Hostname
echo "homeauto-kiosk" > "$TARGET_MNT/etc/hostname"

# Root password and SSH (root login with password allowed)
printf 'root:%s\n' "$ROOT_PASS" | chroot "$TARGET_MNT" chpasswd -c sha512
if [ -f "$TARGET_MNT/etc/ssh/sshd_config" ]; then
  echo "PermitRootLogin yes" >> "$TARGET_MNT/etc/ssh/sshd_config"
fi

if [ -n "$WIFI_SSID" ]; then
  echo "==> Writing Wi-Fi credentials for SSID: ${WIFI_SSID}..."
  mkdir -p "$TARGET_MNT/etc/wpa_supplicant"
  cat << EOF > "$TARGET_MNT/etc/wpa_supplicant/wpa_supplicant.conf"
ctrl_interface=/var/run/wpa_supplicant
update_config=1

network={
    ssid="${WIFI_SSID}"
    psk="${WIFI_PASS}"
}
EOF
  chmod 600 "$TARGET_MNT/etc/wpa_supplicant/wpa_supplicant.conf"

  cat << 'EOF' > "$TARGET_MNT/etc/network/interfaces"
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp

auto wlan0
iface wlan0 inet dhcp
    wpa-conf /etc/wpa_supplicant/wpa_supplicant.conf
EOF
else
  cat << 'EOF' > "$TARGET_MNT/etc/network/interfaces"
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOF
fi

# 10. Copy Kiosk Configuration & Autostart Scripts
cat << EOF > "$TARGET_MNT/etc/homeauto-kiosk.conf"
HOMEAUTO_SERVER="${HOMEAUTO_SERVER}"
TOUCHSCREEN_TRANSFORMATION=""
DISABLE_GPU=0
EOF

mkdir -p "$TARGET_MNT/usr/local/bin"
cp /usr/local/bin/homeauto-kiosk "$TARGET_MNT/usr/local/bin/homeauto-kiosk" 2>/dev/null || \
cp /root/kiosk_boot.sh "$TARGET_MNT/usr/local/bin/homeauto-kiosk" 2>/dev/null || true
chmod +x "$TARGET_MNT/usr/local/bin/homeauto-kiosk"

# Inittab for automatic startup on tty1
cat << 'EOF' > "$TARGET_MNT/etc/inittab"
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::wait:/sbin/openrc default

tty1::respawn:/bin/sh /usr/local/bin/homeauto-kiosk
tty2::respawn:/sbin/getty 38400 tty2

::ctrlaltdel:/sbin/reboot
::shutdown:/sbin/openrc shutdown
EOF

# Enable runlevel services
mkdir -p "$TARGET_MNT/etc/runlevels/sysinit" "$TARGET_MNT/etc/runlevels/boot" "$TARGET_MNT/etc/runlevels/default" "$TARGET_MNT/etc/runlevels/shutdown"
for svc in devfs dmesg udev udev-trigger; do
  ln -sf "/etc/init.d/$svc" "$TARGET_MNT/etc/runlevels/sysinit/$svc" 2>/dev/null || true
done
for svc in modules sysctl hostname bootmisc root localmount syslog networking; do
  ln -sf "/etc/init.d/$svc" "$TARGET_MNT/etc/runlevels/boot/$svc" 2>/dev/null || true
done
for svc in local dbus alsa sshd; do
  ln -sf "/etc/init.d/$svc" "$TARGET_MNT/etc/runlevels/default/$svc" 2>/dev/null || true
done
for svc in mount-ro killprocs savecache; do
  ln -sf "/etc/init.d/$svc" "$TARGET_MNT/etc/runlevels/shutdown/$svc" 2>/dev/null || true
done
if [ -n "$WIFI_SSID" ]; then
  ln -sf /etc/init.d/wpa_supplicant "$TARGET_MNT/etc/runlevels/boot/wpa_supplicant" 2>/dev/null || true
fi

# 11. Install GRUB Bootloader for both UEFI and Legacy BIOS
echo "==> Installing GRUB bootloader on ${CHOSEN_DEV} (UEFI + BIOS)..."

# Mount virtual filesystems for chroot
for fs in dev proc sys; do
  mount --bind "/$fs" "$TARGET_MNT/$fs"
done

# The initramfs must be able to mount an ext4 root on a USB disk
mkdir -p "$TARGET_MNT/etc/mkinitfs"
echo 'features="ata base ide scsi usb virtio ext4"' > "$TARGET_MNT/etc/mkinitfs/mkinitfs.conf"
KVER=$(ls "$TARGET_MNT/lib/modules" 2>/dev/null | head -n1)
if [ -n "$KVER" ]; then
  chroot "$TARGET_MNT" mkinitfs -o /boot/initramfs-lts "$KVER" || true
fi
if [ ! -f "$TARGET_MNT/boot/vmlinuz-lts" ] || [ ! -f "$TARGET_MNT/boot/initramfs-lts" ]; then
  echo "❌ Kernel or initramfs missing in /boot of the new system:"
  ls -l "$TARGET_MNT/boot"
  exit 1
fi

# Install GRUB EFI (Removable fallback boot path for thin clients)
EFI_OK=0
if chroot "$TARGET_MNT" grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=BOOT --removable --no-nvram; then
  EFI_OK=1
else
  echo "⚠️  GRUB UEFI install failed (see the error above)."
fi

# Install GRUB Legacy BIOS (uses the BIOS boot partition)
BIOS_OK=0
if chroot "$TARGET_MNT" grub-install --target=i386-pc "${CHOSEN_DEV}"; then
  BIOS_OK=1
else
  echo "⚠️  GRUB legacy BIOS install failed (see the error above)."
fi

if [ "$EFI_OK" -eq 0 ] && [ "$BIOS_OK" -eq 0 ]; then
  echo "❌ No bootloader could be installed; the USB drive will not boot."
  exit 1
fi

# Generate grub.cfg
mkdir -p "$TARGET_MNT/boot/grub"
cat << 'EOF' > "$TARGET_MNT/boot/grub/grub.cfg"
set default=0
set timeout=2

menuentry "HomeAuto Touchscreen Kiosk" {
    search --no-floppy --label --set=root homeauto-root
    linux /boot/vmlinuz-lts root=LABEL=homeauto-root modules=ext4 usbdelay=5 usbcore.autosuspend=-1 net.ifnames=0 quiet console=tty0
    initrd /boot/initramfs-lts
}
EOF

# 12. Cleanup & Unmount
echo "==> Finalizing installation and unmounting..."
sync
for fs in sys proc dev; do
  umount "$TARGET_MNT/$fs" 2>/dev/null || true
done
umount "$TARGET_MNT/boot/efi" 2>/dev/null || true
umount "$TARGET_MNT" 2>/dev/null || true

# Re-mount read-only and check that what the BIOS needs is really on the stick
echo "==> Verifying the boot files on ${CHOSEN_DEV}..."
VERIFY_MNT="/mnt/usb-verify"
mkdir -p "$VERIFY_MNT"
if dd if="${CHOSEN_DEV}" bs=512 count=1 2>/dev/null | grep -q "GRUB"; then
  echo "  ✓ Legacy BIOS: GRUB boot code found in the first sector"
else
  echo "  ✗ Legacy BIOS: NO GRUB boot code in the first sector"
fi
if mount -o ro "${PART_BOOT}" "$VERIFY_MNT" 2>/dev/null; then
  echo "  EFI partition: $(ls "$VERIFY_MNT/EFI" 2>/dev/null | tr '\n' ' ')"
  if [ -f "$VERIFY_MNT/EFI/BOOT/BOOTX64.EFI" ]; then
    echo "  ✓ UEFI: EFI/BOOT/BOOTX64.EFI present"
  else
    echo "  ✗ UEFI: EFI/BOOT/BOOTX64.EFI MISSING"
  fi
  umount "$VERIFY_MNT" 2>/dev/null || true
else
  echo "  ✗ Could not mount the EFI partition ${PART_BOOT}"
fi
if mount -o ro "${PART_ROOT}" "$VERIFY_MNT" 2>/dev/null; then
  if grep -q "HomeAuto Touchscreen Kiosk" "$VERIFY_MNT/boot/grub/grub.cfg" 2>/dev/null; then
    echo "  ✓ boot/grub/grub.cfg contains the HomeAuto entry"
  else
    echo "  ✗ boot/grub/grub.cfg is missing or has no HomeAuto entry"
  fi
  echo "  /boot: $(ls "$VERIFY_MNT/boot" 2>/dev/null | tr '\n' ' ')"
  umount "$VERIFY_MNT" 2>/dev/null || true
else
  echo "  ✗ Could not mount the root partition ${PART_ROOT}"
fi
echo "  Partition table:"
parted -s "${CHOSEN_DEV}" print 2>/dev/null | grep -E '^ ?[0-9]|Partition Table' | sed 's/^/    /'

echo ""
echo "=========================================================="
echo "🎉 HomeAuto Kiosk installed successfully onto ${CHOSEN_DEV}!"
[ "$EFI_OK" -eq 1 ] && echo "   Bootloader: UEFI OK" || echo "   Bootloader: UEFI not installed"
[ "$BIOS_OK" -eq 1 ] && echo "   Bootloader: Legacy BIOS OK" || echo "   Bootloader: Legacy BIOS not installed"
echo "=========================================================="
echo "Next Steps:"
echo "  1. You can now reboot the thin client."
echo "  2. In BIOS/UEFI, set ${CHOSEN_DEV} (the drive you just installed) as the 1st Boot Device."
echo "     If you installed onto the internal drive, unplug any USB stick first."
echo "  3. The thin client will boot directly from this drive and"
echo "     automatically display HomeAuto at ${HOMEAUTO_SERVER}"
echo "=========================================================="
