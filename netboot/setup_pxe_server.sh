#!/usr/bin/env bash
set -e

# ==========================================================
# HomeAuto Netboot (PXE) Server Installer & Configurator
# Compatible with: Debian / Ubuntu / Fedora / Proxmox Host / Proxmox LXC
# ==========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Privilege check
if [ "$EUID" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    echo "Error: This script must be run as root or with sudo."
    exit 1
  fi
else
  SUDO=""
fi

echo "=========================================================="
echo "🏡 HomeAuto Netboot (PXE) Server Setup"
echo "=========================================================="

# 1. Detect Network Interfaces and Default IP
DEFAULT_IFACE="$(ip route show default 2>/dev/null | awk '/default/ {print $5}' | head -n1)"
DEFAULT_IFACE="${DEFAULT_IFACE:-eth0}"
DEFAULT_IP="$(ip -4 addr show dev "$DEFAULT_IFACE" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1)"
DEFAULT_IP="${DEFAULT_IP:-127.0.0.1}"

# 2. Gather Configuration
if [ -n "$1" ]; then
  HOMEAUTO_SERVER="$1"
else
  echo ""
  read -r -p "Enter HomeAuto Server URL [http://${DEFAULT_IP}:80]: " input_server
  HOMEAUTO_SERVER="${input_server:-http://${DEFAULT_IP}:80}"
fi
HOMEAUTO_SERVER="${HOMEAUTO_SERVER%/}"

if [ -n "$2" ]; then
  PXE_SERVER_IP="$2"
else
  read -r -p "Enter this PXE Server IP address [${DEFAULT_IP}]: " input_ip
  PXE_SERVER_IP="${input_ip:-${DEFAULT_IP}}"
fi

echo ""
echo "Select DHCP / PXE Mode:"
echo "  1) ProxyDHCP (Recommended) - Coexists with your existing home router."
echo "     Doesn't assign IPs; only answers PXE boot requests."
echo "  2) TFTP / HTTP Only - You will configure Option 66/67 on your router (pfSense/UniFi/etc)."
echo "  3) Full DHCP Server - Assigns IP addresses and PXE boot (for dedicated/isolated network)."
echo ""
read -r -p "Choose mode [1]: " dhcp_choice
dhcp_choice="${dhcp_choice:-1}"

case "$dhcp_choice" in
  2) DHCP_MODE="tftp_only" ;;
  3) DHCP_MODE="full" ;;
  *) DHCP_MODE="proxy" ;;
esac

# 3. Install Required Packages
echo "==> Installing dnsmasq, nginx, pxelinux, syslinux, curl, wget, tar..."
if command -v apt-get >/dev/null 2>&1; then
  $SUDO apt-get update -y
  $SUDO apt-get install -y dnsmasq nginx pxelinux syslinux-common curl wget tar ca-certificates ipxe || \
  $SUDO apt-get install -y dnsmasq nginx curl wget tar ca-certificates
elif command -v dnf >/dev/null 2>&1; then
  $SUDO dnf install -y dnsmasq nginx syslinux syslinux-tftpboot curl wget tar ca-certificates || true
else
  echo "Error: Unsupported distribution (neither apt-get nor dnf found)."
  exit 1
fi

# 4. Set up Directories
TFTP_DIR="/srv/tftp"
HTTP_DIR="/var/www/html/alpine"
$SUDO mkdir -p "$TFTP_DIR/alpine" "$TFTP_DIR/pxelinux.cfg" "$HTTP_DIR"

# 5. Set up Legacy BIOS Bootloader (PXELINUX - 100% Realtek UNDI Compatible)
echo "==> Setting up PXELINUX for Legacy BIOS clients..."

# Copy pxelinux.0
for src in /usr/lib/PXELINUX/pxelinux.0 /usr/lib/syslinux/modules/bios/lpxelinux.0 /usr/lib/syslinux/pxelinux.0 /usr/share/syslinux/pxelinux.0; do
  if [ -f "$src" ]; then
    $SUDO cp "$src" "$TFTP_DIR/pxelinux.0"
    break
  fi
done

# Copy Syslinux C32 modules
for mod_dir in /usr/lib/syslinux/modules/bios /usr/lib/syslinux /usr/share/syslinux; do
  if [ -d "$mod_dir" ]; then
    for c32 in ldlinux.c32 menu.c32 libutil.c32 libcom32.c32 reboot.c32 poweroff.c32 vesamenu.c32; do
      if [ -f "$mod_dir/$c32" ]; then
        $SUDO cp "$mod_dir/$c32" "$TFTP_DIR/$c32" 2>/dev/null || true
      fi
    done
    break
  fi
done

# If syslinux files not found locally, download reliable prebuilt PXELINUX binaries
if [ ! -f "$TFTP_DIR/pxelinux.0" ] || [ ! -f "$TFTP_DIR/ldlinux.c32" ]; then
  echo "    Downloading PXELINUX core files..."
  SYSLINUX_URL="https://mirrors.edge.kernel.org/pub/linux/utils/boot/syslinux/syslinux-6.03.tar.gz"
  TMP_SYS="$(mktemp -d)"
  if wget -q -O "$TMP_SYS/syslinux.tar.gz" "$SYSLINUX_URL"; then
    tar -xzf "$TMP_SYS/syslinux.tar.gz" -C "$TMP_SYS"
    $SUDO cp "$TMP_SYS"/syslinux-*/bios/core/pxelinux.0 "$TFTP_DIR/" 2>/dev/null || true
    $SUDO cp "$TMP_SYS"/syslinux-*/bios/com32/elfiamk/ldlinux.c32 "$TFTP_DIR/" 2>/dev/null || \
    $SUDO cp "$TMP_SYS"/syslinux-*/bios/com32/modules/*.c32 "$TFTP_DIR/" 2>/dev/null || true
    $SUDO cp "$TMP_SYS"/syslinux-*/bios/com32/menu/*.c32 "$TFTP_DIR/" 2>/dev/null || true
    $SUDO cp "$TMP_SYS"/syslinux-*/bios/com32/lib/*.c32 "$TFTP_DIR/" 2>/dev/null || true
    $SUDO cp "$TMP_SYS"/syslinux-*/bios/com32/libutil/*.c32 "$TFTP_DIR/" 2>/dev/null || true
  fi
  rm -rf "$TMP_SYS"
fi

# Set up UEFI iPXE
echo "==> Setting up iPXE bootloader for UEFI clients..."
$SUDO wget -q -O "$TFTP_DIR/ipxe.efi" "http://boot.ipxe.org/ipxe.efi" || true
$SUDO wget -q -O "$TFTP_DIR/ipxe.kpxe" "http://boot.ipxe.org/ipxe.kpxe" || true

# 6. Download Alpine Linux Netboot Files (x86_64)
ALPINE_VERSION="v3.20"
ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/releases/x86_64/netboot"

echo "==> Downloading Alpine Linux ${ALPINE_VERSION} Netboot kernel & initramfs..."
for file in vmlinuz-lts initramfs-lts modloop-lts; do
  if [ ! -f "$HTTP_DIR/$file" ]; then
    echo "    Downloading $file..."
    $SUDO wget -q --show-progress -O "$HTTP_DIR/$file" "${ALPINE_MIRROR}/$file"
  else
    echo "    $file already present."
  fi
done

# Copy kernel & initramfs to TFTP for PXELINUX
$SUDO cp "$HTTP_DIR/vmlinuz-lts" "$TFTP_DIR/alpine/vmlinuz-lts"
$SUDO cp "$HTTP_DIR/initramfs-lts" "$TFTP_DIR/alpine/initramfs-lts"

# 7. Generate PXELINUX Menu (Legacy BIOS)
echo "==> Generating PXELINUX configuration (pxelinux.cfg/default)..."
cat << EOF | $SUDO tee "$TFTP_DIR/pxelinux.cfg/default" >/dev/null
DEFAULT menu.c32
PROMPT 0
TIMEOUT 50
ONTIMEOUT live

MENU TITLE 🏡 HomeAuto 15" Touchscreen Kiosk (Legacy BIOS Netboot)

LABEL live
    MENU LABEL 1. ^Run Live Kiosk in RAM (Diskless)
    MENU DEFAULT
    KERNEL alpine/vmlinuz-lts
    INITRD alpine/initramfs-lts
    APPEND alpine_repo=http://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/main/ modloop=http://${PXE_SERVER_IP}/alpine/modloop-lts apkovl=http://${PXE_SERVER_IP}/alpine/homeauto-kiosk.apkovl.tar.gz console=tty0 usbcore.autosuspend=-1 quiet

LABEL install_usb
    MENU LABEL 2. ^Install Kiosk to USB Storage / Disk
    KERNEL alpine/vmlinuz-lts
    INITRD alpine/initramfs-lts
    APPEND alpine_repo=http://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/main/ modloop=http://${PXE_SERVER_IP}/alpine/modloop-lts apkovl=http://${PXE_SERVER_IP}/alpine/homeauto-kiosk.apkovl.tar.gz homeauto_action=install_usb console=tty0 usbcore.autosuspend=-1 quiet

LABEL reboot
    MENU LABEL 3. ^Reboot System
    COM32 reboot.c32

LABEL poweroff
    MENU LABEL 4. ^Power Off
    COM32 poweroff.c32
EOF

# 8. Generate iPXE Boot Script (UEFI)
echo "==> Generating iPXE boot script (boot.ipxe)..."
cat << EOF | $SUDO tee "$HTTP_DIR/boot.ipxe" >/dev/null
#!ipxe
set base-url http://${PXE_SERVER_IP}/alpine

# Boot Menu
menu 🏡 HomeAuto 15" Touchscreen Kiosk - Network Boot
item --gap --             ------------------------- Boot Options -------------------------
item --default live       1. 🚀 Run Live Kiosk in RAM (Diskless)
item install_usb          2. 💾 Install Kiosk to USB Storage / Disk
item --gap --             ------------------------- Management ---------------------------
item reboot               3. 🔄 Reboot System
item poweroff             4. ⏻ Power Off

choose --timeout 5000 --default live target && goto \${target}

:live
echo Booting Live Kiosk into RAM...
kernel \${base-url}/vmlinuz-lts alpine_repo=http://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/main/ modloop=\${base-url}/modloop-lts apkovl=\${base-url}/homeauto-kiosk.apkovl.tar.gz console=tty0 usbcore.autosuspend=-1 quiet
initrd \${base-url}/initramfs-lts
boot

:install_usb
echo Booting USB Installer...
kernel \${base-url}/vmlinuz-lts alpine_repo=http://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/main/ modloop=\${base-url}/modloop-lts apkovl=\${base-url}/homeauto-kiosk.apkovl.tar.gz homeauto_action=install_usb console=tty0 usbcore.autosuspend=-1 quiet
initrd \${base-url}/initramfs-lts
boot

:reboot
reboot

:poweroff
poweroff
EOF

# Copy boot.ipxe to TFTP root as well
$SUDO cp "$HTTP_DIR/boot.ipxe" "$TFTP_DIR/boot.ipxe"

# 8. Build the Kiosk Overlay (.apkovl)
echo "==> Building HomeAuto Alpine apkovl overlay..."
chmod +x "$SCRIPT_DIR/build_kiosk_image.sh"
chmod +x "$SCRIPT_DIR/kiosk_boot.sh"
$SUDO "$SCRIPT_DIR/build_kiosk_image.sh" "$HTTP_DIR" "$HOMEAUTO_SERVER" "homeauto-kiosk"

# 9. Configure Dnsmasq
echo "==> Configuring dnsmasq for PXE (${DHCP_MODE} mode)..."

DNSMASQ_CONF="/etc/dnsmasq.d/homeauto-pxe.conf"

case "$DHCP_MODE" in
  proxy)
    cat << EOF | $SUDO tee "$DNSMASQ_CONF" >/dev/null
# HomeAuto ProxyDHCP Configuration
# Coexists with existing home router

interface=${DEFAULT_IFACE}
bind-interfaces

# Enable ProxyDHCP (respond to PXE requests only, no IP leasing)
dhcp-range=${PXE_SERVER_IP},proxy

# Enable TFTP Server
enable-tftp
tftp-root=${TFTP_DIR}

# Client Architecture Matching (BIOS vs UEFI)
dhcp-match=set:bios,option:client-arch,0
dhcp-match=set:efi-x86_64,option:client-arch,7
dhcp-match=set:efi-x86_64,option:client-arch,9

# iPXE user-class tag detection
dhcp-userclass=set:ipxe,iPXE

# Boot file selection
# 1. If already running iPXE -> load boot.ipxe over HTTP
dhcp-boot=tag:ipxe,http://${PXE_SERVER_IP}/alpine/boot.ipxe
dhcp-option=tag:ipxe,67,http://${PXE_SERVER_IP}/alpine/boot.ipxe

# 2. If UEFI x86_64 -> chainload ipxe.efi via TFTP
dhcp-boot=tag:efi-x86_64,ipxe.efi,,${PXE_SERVER_IP}

# 3. If Legacy BIOS -> boot pxelinux.0 directly via TFTP
dhcp-boot=tag:bios,pxelinux.0,,${PXE_SERVER_IP}

# Default fallback
dhcp-boot=pxelinux.0,,${PXE_SERVER_IP}

# ProxyDHCP service entries
pxe-service=tag:!ipxe,x86PC,"Boot HomeAuto Kiosk (Legacy BIOS)",pxelinux.0
pxe-service=tag:!ipxe,x86-64_EFI,"Boot HomeAuto Kiosk (UEFI)",ipxe.efi
pxe-service=tag:ipxe,x86-64_EFI,"Boot HomeAuto iPXE",http://${PXE_SERVER_IP}/alpine/boot.ipxe
EOF
    ;;

  full)
    SUBNET_PREFIX="$(echo "$PXE_SERVER_IP" | cut -d. -f1-3)"
    cat << EOF | $SUDO tee "$DNSMASQ_CONF" >/dev/null
# HomeAuto Full DHCP & PXE Configuration

interface=${DEFAULT_IFACE}
bind-interfaces

# DHCP IP Range (adjust if needed)
dhcp-range=${SUBNET_PREFIX}.150,${SUBNET_PREFIX}.200,255.255.255.0,12h

# Enable TFTP Server
enable-tftp
tftp-root=${TFTP_DIR}

# Architecture matching
dhcp-match=set:bios,option:client-arch,0
dhcp-match=set:efi-x86_64,option:client-arch,7
dhcp-match=set:efi-x86_64,option:client-arch,9

dhcp-userclass=set:ipxe,iPXE

# Boot files
dhcp-boot=tag:ipxe,http://${PXE_SERVER_IP}/alpine/boot.ipxe
dhcp-option=tag:ipxe,67,http://${PXE_SERVER_IP}/alpine/boot.ipxe
dhcp-boot=tag:efi-x86_64,ipxe.efi,,${PXE_SERVER_IP}
dhcp-boot=tag:bios,pxelinux.0,,${PXE_SERVER_IP}
dhcp-boot=pxelinux.0,,${PXE_SERVER_IP}
EOF
    ;;

  tftp_only)
    cat << EOF | $SUDO tee "$DNSMASQ_CONF" >/dev/null
# HomeAuto TFTP Only Configuration

interface=${DEFAULT_IFACE}
bind-interfaces

# Enable TFTP Server
enable-tftp
tftp-root=${TFTP_DIR}
EOF
    ;;
esac

# 10. Configure Nginx to serve the netboot assets
echo "==> Configuring Nginx..."
NGINX_CONF="/etc/nginx/sites-available/default"
if [ -f "$NGINX_CONF" ]; then
  # Ensure /var/www/html is served and directory listing or static files are enabled
  $SUDO systemctl reload nginx 2>/dev/null || $SUDO systemctl restart nginx 2>/dev/null || true
elif [ -d "/etc/nginx/default.d" ]; then
  # Fedora/RHEL: default server root is /usr/share/nginx/html, so expose /alpine/ explicitly
  cat << EOF | $SUDO tee /etc/nginx/default.d/homeauto-pxe.conf >/dev/null
location /alpine/ {
    alias ${HTTP_DIR}/;
}
EOF
fi

# 11. Restart and Enable Services
echo "==> Starting and enabling services..."
$SUDO systemctl restart dnsmasq
$SUDO systemctl enable dnsmasq
$SUDO systemctl restart nginx
$SUDO systemctl enable nginx

echo ""
echo "=========================================================="
echo "🎉 HomeAuto Netboot Server Setup Complete!"
echo "=========================================================="
echo "PXE Server IP      : ${PXE_SERVER_IP}"
echo "HomeAuto Server    : ${HOMEAUTO_SERVER}"
echo "TFTP Directory     : ${TFTP_DIR}"
echo "HTTP Assets        : http://${PXE_SERVER_IP}/alpine/"
echo "DHCP Mode          : ${DHCP_MODE}"
echo ""
if [ "$DHCP_MODE" = "tftp_only" ]; then
  echo "Router Configuration (DHCP Option 66 / 67):"
  echo "  - TFTP Next-Server (Option 66): ${PXE_SERVER_IP}"
  echo "  - Bootfile Name    (Option 67): ipxe.efi (UEFI) or undionly.kpxe (BIOS)"
elif [ "$DHCP_MODE" = "proxy" ]; then
  echo "ProxyDHCP is active. No router DHCP changes are needed!"
fi
echo ""
echo "Thin Client Instructions:"
echo "  1. Connect thin client to the same network via Ethernet."
echo "  2. Power on thin client and enter BIOS/UEFI boot menu (F12 / Del / F10)."
echo "  3. Select Network Boot / PXE Boot."
echo "  4. The 15\" Touchscreen Kiosk will boot into RAM and display HomeAuto!"
echo "=========================================================="
