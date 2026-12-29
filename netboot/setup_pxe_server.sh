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
echo "==> Installing dnsmasq, nginx, curl, wget, tar..."
if command -v apt-get >/dev/null 2>&1; then
  $SUDO apt-get update -y
  $SUDO apt-get install -y dnsmasq nginx curl wget tar ca-certificates ipxe
elif command -v dnf >/dev/null 2>&1; then
  $SUDO dnf install -y dnsmasq nginx curl wget tar ca-certificates
  # iPXE binaries are optional; the script downloads them if the package is unavailable
  $SUDO dnf install -y ipxe-bootimgs-x86 2>/dev/null || $SUDO dnf install -y ipxe-bootimgs 2>/dev/null || true
else
  echo "Error: Unsupported distribution (neither apt-get nor dnf found)."
  exit 1
fi

# 4. Set up Directories
TFTP_DIR="/srv/tftp"
HTTP_DIR="/var/www/html/alpine"
$SUDO mkdir -p "$TFTP_DIR" "$HTTP_DIR"

# 5. Fetch or Link iPXE Bootloaders (UEFI & Legacy BIOS)
echo "==> Setting up iPXE bootloader binaries..."
# Legacy BIOS iPXE
if [ -f "/usr/lib/ipxe/undionly.kpxe" ]; then
  $SUDO cp "/usr/lib/ipxe/undionly.kpxe" "$TFTP_DIR/undionly.kpxe"
elif [ -f "/usr/share/ipxe/undionly.kpxe" ]; then
  $SUDO cp "/usr/share/ipxe/undionly.kpxe" "$TFTP_DIR/undionly.kpxe"
else
  echo "Downloading undionly.kpxe..."
  $SUDO wget -q -O "$TFTP_DIR/undionly.kpxe" "http://boot.ipxe.org/undionly.kpxe" || true
fi

# UEFI x86_64 iPXE
if [ -f "/usr/lib/ipxe/ipxe.efi" ]; then
  $SUDO cp "/usr/lib/ipxe/ipxe.efi" "$TFTP_DIR/ipxe.efi"
elif [ -f "/usr/lib/ipxe/ipxe-x86_64.efi" ]; then
  $SUDO cp "/usr/lib/ipxe/ipxe-x86_64.efi" "$TFTP_DIR/ipxe.efi"
elif [ -f "/usr/share/ipxe/ipxe-x86_64.efi" ]; then
  $SUDO cp "/usr/share/ipxe/ipxe-x86_64.efi" "$TFTP_DIR/ipxe.efi"
elif [ -f "/usr/share/ipxe/ipxe.efi" ]; then
  $SUDO cp "/usr/share/ipxe/ipxe.efi" "$TFTP_DIR/ipxe.efi"
else
  echo "Downloading ipxe.efi..."
  $SUDO wget -q -O "$TFTP_DIR/ipxe.efi" "http://boot.ipxe.org/ipxe.efi" || true
fi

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

# 7. Generate iPXE Boot Script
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
kernel \${base-url}/vmlinuz-lts alpine_repo=http://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/main/ modloop=\${base-url}/modloop-lts apkovl=\${base-url}/homeauto-kiosk.apkovl.tar.gz console=tty0 quiet
initrd \${base-url}/initramfs-lts
boot

:install_usb
echo Booting USB Installer...
kernel \${base-url}/vmlinuz-lts alpine_repo=http://dl-cdn.alpinelinux.org/alpine/${ALPINE_VERSION}/main/ modloop=\${base-url}/modloop-lts apkovl=\${base-url}/homeauto-kiosk.apkovl.tar.gz homeauto_action=install_usb console=tty0 quiet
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

# 2. If UEFI x86_64 -> chainload ipxe.efi via TFTP
dhcp-boot=tag:efi-x86_64,ipxe.efi,,${PXE_SERVER_IP}

# 3. If Legacy BIOS -> chainload undionly.kpxe via TFTP
dhcp-boot=tag:bios,undionly.kpxe,,${PXE_SERVER_IP}

# Default fallback
dhcp-boot=undionly.kpxe,,${PXE_SERVER_IP}
pxe-service=tag:!ipxe,x86PC,"Boot HomeAuto Kiosk (BIOS)",undionly.kpxe
pxe-service=tag:!ipxe,x86-64_EFI,"Boot HomeAuto Kiosk (UEFI)",ipxe.efi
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
dhcp-boot=tag:efi-x86_64,ipxe.efi,,${PXE_SERVER_IP}
dhcp-boot=tag:bios,undionly.kpxe,,${PXE_SERVER_IP}
dhcp-boot=undionly.kpxe,,${PXE_SERVER_IP}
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
