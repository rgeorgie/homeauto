#!/usr/bin/env bash
set -e

# ==========================================================
# HomeAuto Netboot Kiosk - Alpine apkovl Image Builder
# Creates the diskless Alpine Linux RAM overlay package
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="${1:-/var/www/html/alpine}"
HOMEAUTO_SERVER_URL="${2:-http://127.0.0.1:80}"
HOSTNAME="${3:-homeauto-kiosk}"

mkdir -p "$OUTPUT_DIR"
BUILD_DIR="$(mktemp -d -t homeauto-apkovl-XXXXXX)"

cleanup() {
  rm -rf "$BUILD_DIR"
}
trap cleanup EXIT

echo "==> Building HomeAuto diskless kiosk overlay (apkovl)..."
echo "    Target Server : ${HOMEAUTO_SERVER_URL}"
echo "    Output Directory : ${OUTPUT_DIR}"

# 1. Create directory structure
mkdir -p "$BUILD_DIR/etc/apk"
mkdir -p "$BUILD_DIR/etc/local.d"
mkdir -p "$BUILD_DIR/etc/network"
mkdir -p "$BUILD_DIR/etc/init.d"
mkdir -p "$BUILD_DIR/usr/local/bin"
mkdir -p "$BUILD_DIR/root"

# 2. Define APK packages to load into RAM
cat << 'EOF' > "$BUILD_DIR/etc/apk/world"
alpine-base
xorg-server
xf86-video-intel
xf86-video-modesetting
xf86-video-fbdev
xf86-video-vesa
xf86-video-amdgpu
xf86-video-ati
xf86-input-libinput
xf86-input-evdev
xinit
xrandr
xset
xinput
chromium
unclutter-xfixes
font-noto
font-dejavu
eudev
eudev-libs
dbus
alsa-utils
alsa-lib
dhcpcd
wpa_supplicant
wireless-tools
iw
curl
ca-certificates
jq
tzdata
e2fsprogs
dosfstools
parted
util-linux
grub-efi
grub-bios
sfdisk
EOF

# 3. Configure Network Interfaces
cat << 'EOF' > "$BUILD_DIR/etc/network/interfaces"
auto lo
iface lo inet loopback

auto eth0
iface eth0 inet dhcp
EOF

# 4. Set Hostname
echo "$HOSTNAME" > "$BUILD_DIR/etc/hostname"

# 5. Set up inittab for headless autologin on tty1
cat << 'EOF' > "$BUILD_DIR/etc/inittab"
# /etc/inittab
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::wait:/sbin/openrc default

# Start kiosk on tty1 automatically
tty1::respawn:/bin/sh /usr/local/bin/homeauto-kiosk
tty2::respawn:/sbin/getty 38400 tty2

::ctrlaltdel:/sbin/reboot
::shutdown:/sbin/openrc shutdown
EOF

# 6. Store HomeAuto Server Config
cat << EOF > "$BUILD_DIR/etc/homeauto-kiosk.conf"
HOMEAUTO_SERVER="${HOMEAUTO_SERVER_URL}"
TOUCHSCREEN_TRANSFORMATION=""
DISABLE_GPU=0
EOF

# 7. Copy runtime kiosk boot script
# (not in /etc/local.d: the OpenRC "local" service runs *.start files in the foreground,
#  and this script never exits, which would hang boot. It is launched from inittab instead.)
cp "$SCRIPT_DIR/kiosk_boot.sh" "$BUILD_DIR/usr/local/bin/homeauto-kiosk"
chmod +x "$BUILD_DIR/usr/local/bin/homeauto-kiosk"

# 8. Copy USB installer script into PATH
cp "$SCRIPT_DIR/install_to_usb.sh" "$BUILD_DIR/usr/local/bin/install_to_usb"
chmod +x "$BUILD_DIR/usr/local/bin/install_to_usb"
ln -sf /usr/local/bin/install_to_usb "$BUILD_DIR/usr/local/bin/install_to_usb.sh"

# 8. Create OpenRC service registration
mkdir -p "$BUILD_DIR/etc/runlevels/default"
mkdir -p "$BUILD_DIR/etc/runlevels/boot"
mkdir -p "$BUILD_DIR/etc/runlevels/sysinit"

# Enable essential boot services
# Alpine's initramfs only adds its default services (modloop, modules, hostname, ...) when the
# apkovl has no say or contains /etc/.default_boot_services. We use udev instead of mdev, so
# enable the needed ones explicitly. modloop mounts modloop-lts (kernel modules) from the
# modloop= URL; without it modules such as sd_mod/usb_storage cannot be loaded.
for svc in devfs dmesg modloop udev udev-trigger; do
  ln -sf "/etc/init.d/$svc" "$BUILD_DIR/etc/runlevels/sysinit/$svc"
done
for svc in modules sysctl hostname bootmisc syslog; do
  ln -sf "/etc/init.d/$svc" "$BUILD_DIR/etc/runlevels/boot/$svc"
done
ln -sf /etc/init.d/networking "$BUILD_DIR/etc/runlevels/boot/networking" 2>/dev/null || true
ln -sf /etc/init.d/local "$BUILD_DIR/etc/runlevels/default/local" 2>/dev/null || true
ln -sf /etc/init.d/dbus "$BUILD_DIR/etc/runlevels/default/dbus" 2>/dev/null || true
ln -sf /etc/init.d/alsa "$BUILD_DIR/etc/runlevels/default/alsa" 2>/dev/null || true

# 9. Pack into apkovl tarball (hostname.apkovl.tar.gz)
APKOVL_FILE="$OUTPUT_DIR/${HOSTNAME}.apkovl.tar.gz"
echo "==> Packaging into ${APKOVL_FILE}..."
(
  cd "$BUILD_DIR"
  tar -czf "$APKOVL_FILE" etc usr root
)

echo "✓ Overlay built successfully: ${APKOVL_FILE}"
