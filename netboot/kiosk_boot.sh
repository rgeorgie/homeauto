#!/bin/sh
# ==========================================================
# HomeAuto Netboot Kiosk - Alpine Linux Runtime Boot Script
# Runs inside the diskless Alpine RAM environment on boot
# ==========================================================

export DISPLAY="${DISPLAY:-:0}"
export HOME="/root"

# Configuration file or kernel parameters
CONFIG_FILE="/etc/homeauto-kiosk.conf"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck source=/dev/null
  . "$CONFIG_FILE"
fi

# Fallback server URL if not specified
HOMEAUTO_SERVER="${HOMEAUTO_SERVER:-http://127.0.0.1:80}"
SERVER_URL="${HOMEAUTO_SERVER%/}"
KIOSK_URL="${SERVER_URL}/?kiosk=1"

echo "=========================================================="
echo "🏡 HomeAuto 15\" Touchscreen Kiosk (Netboot Diskless)"
echo "Target Server: ${SERVER_URL}"
echo "=========================================================="

# Make sure the USB keyboard / touchscreen (HID) drivers are loaded before anything asks for input
for mod in usbhid hid_generic hid_multitouch evdev; do
  modprobe "$mod" 2>/dev/null || true
done

# Keep USB devices powered: an idle keyboard that autosuspends can stop responding (also set via usbcore.autosuspend=-1)
echo -1 > /sys/module/usbcore/parameters/autosuspend 2>/dev/null || true
for ctl in /sys/bus/usb/devices/*/power/control; do
  [ -w "$ctl" ] && echo on > "$ctl" 2>/dev/null
done
true

# Check if USB installation was requested via boot parameter (e.g. from iPXE menu)
CMDLINE=$(cat /proc/cmdline 2>/dev/null || echo "")
if echo "$CMDLINE" | grep -Eq 'homeauto_action=install_usb|install_usb=1|homeauto_install=1'; then
  echo "==> USB Installation requested via kernel boot parameters..."
  if [ -x "/usr/local/bin/install_to_usb" ]; then
    /usr/local/bin/install_to_usb
    echo "Press Enter to reboot..."
    read -r _
    reboot
    exit 0
  fi
fi

# 1. Connect to Wi-Fi if credentials exist
if [ -f "/etc/wpa_supplicant/wpa_supplicant.conf" ] && [ -s "/etc/wpa_supplicant/wpa_supplicant.conf" ]; then
  WLAN_IFACE=$(ip link 2>/dev/null | awk -F: '/^[0-9]+: wl/{print $2}' | tr -d ' ' | head -n1)
  WLAN_IFACE="${WLAN_IFACE:-wlan0}"
  if ip link show "$WLAN_IFACE" >/dev/null 2>&1; then
    echo "Connecting to Wi-Fi network on ${WLAN_IFACE}..."
    ip link set "$WLAN_IFACE" up 2>/dev/null || true
    pkill wpa_supplicant 2>/dev/null || true
    wpa_supplicant -B -i "$WLAN_IFACE" -c /etc/wpa_supplicant/wpa_supplicant.conf 2>/dev/null || true
    if command -v udhcpc >/dev/null 2>&1; then
      udhcpc -i "$WLAN_IFACE" -n -q -t 5 2>/dev/null || true
    elif command -v dhcpcd >/dev/null 2>&1; then
      dhcpcd -w "$WLAN_IFACE" 2>/dev/null || true
    fi
  fi
fi

# 2. Unmute and initialize ALSA audio
if command -v amixer >/dev/null 2>&1; then
  amixer -q set Master 100% unmute 2>/dev/null || true
  amixer -q set PCM 100% unmute 2>/dev/null || true
  amixer -q set Speaker 100% unmute 2>/dev/null || true
fi

# 3. Wait for Network and HomeAuto Server to be online
# Probe "/" (any HTTP response means the server is up); /api/status polls every
# integration and can take longer than the probe timeout.
echo "Waiting for HomeAuto server at ${SERVER_URL}..."
MAX_TRIES=30
TRIES=0
ONLINE=0

while [ $TRIES -lt $MAX_TRIES ]; do
  if command -v curl >/dev/null 2>&1; then
    curl -s -o /dev/null --max-time 5 "${SERVER_URL}/"
    RC=$?
  else
    wget -q -T 5 -O /dev/null "${SERVER_URL}/" 2>/dev/null
    RC=$?
  fi
  if [ $RC -eq 0 ]; then
    echo "✓ HomeAuto server is online and ready!"
    ONLINE=1
    break
  fi
  TRIES=$((TRIES + 1))
  echo "  attempt ${TRIES}/${MAX_TRIES} failed (exit code ${RC}; curl: 7=refused, 28=timeout, 6=DNS lookup)"
  sleep 1
done

if [ $ONLINE -eq 0 ]; then
  echo "WARNING: HomeAuto server at ${SERVER_URL} did not respond within ${MAX_TRIES}s."
  echo "Proceeding with kiosk launch; Chromium will retry automatically."
fi

# 4. Create X11 initialization session script
cat << 'EOF' > /root/.xinitrc
#!/bin/sh

# Disable DPMS and screen blanking
xset s off 2>/dev/null || true
xset -dpms 2>/dev/null || true
xset s noblank 2>/dev/null || true

# Hide mouse cursor on touchscreen
if command -v unclutter >/dev/null 2>&1; then
  pkill unclutter 2>/dev/null || true
  unclutter -idle 0.5 -root &
fi

# Optional Touchscreen Calibration / Rotation
# If TOUCHSCREEN_MATRIX is provided, apply coordinate transformation
if [ -n "$TOUCHSCREEN_TRANSFORMATION" ] && command -v xinput >/dev/null 2>&1; then
  TOUCH_DEV=$(xinput list --name-only | grep -Ei 'touch|egalax|elan|goodix|wacom|hid' | head -n 1)
  if [ -n "$TOUCH_DEV" ]; then
    echo "Applying touch transformation matrix to: $TOUCH_DEV"
    xinput set-prop "$TOUCH_DEV" "Coordinate Transformation Matrix" $TOUCHSCREEN_TRANSFORMATION 2>/dev/null || true
  fi
fi

# Clean up Chromium crashed state flags
for PREFS_FILE in /root/.config/chromium/Default/Preferences; do
  if [ -f "$PREFS_FILE" ]; then
    sed -i 's/"exit_type":"Crashed"/"exit_type":"Normal"/' "$PREFS_FILE" 2>/dev/null || true
    sed -i 's/"exited_cleanly":false/"exited_cleanly":true/' "$PREFS_FILE" 2>/dev/null || true
  fi
done

# Read target URL
CONFIG_FILE="/etc/homeauto-kiosk.conf"
if [ -f "$CONFIG_FILE" ]; then
  . "$CONFIG_FILE"
fi
HOMEAUTO_SERVER="${HOMEAUTO_SERVER:-http://127.0.0.1:80}"
SERVER_URL="${HOMEAUTO_SERVER%/}"
KIOSK_URL="${SERVER_URL}/?kiosk=1"

# Chromium hardware acceleration flags for x86 / Intel / AMD GPUs
GPU_FLAGS="--enable-gpu-rasterization --ignore-gpu-blocklist --enable-zero-copy"
if [ "$DISABLE_GPU" = "1" ]; then
  GPU_FLAGS="--disable-gpu"
fi

# No window manager runs in this X session, so --kiosk cannot make the window fullscreen:
# size Chromium to the current screen resolution explicitly.
SCREEN_RES=$(xrandr 2>/dev/null | awk '/\*/ {print $1; exit}')
WIN_FLAGS=""
if [ -n "$SCREEN_RES" ]; then
  WIN_FLAGS="--window-position=0,0 --window-size=${SCREEN_RES%x*},${SCREEN_RES#*x}"
fi

# Supervisor loop: restart Chromium if it crashes or closes
while true; do
  echo "Launching Chromium Touch Kiosk pointing to ${KIOSK_URL}..."

  chromium-browser \
    --no-sandbox \
    --kiosk \
    $WIN_FLAGS \
    --noerrdialogs \
    --disable-infobars \
    --autoplay-policy=no-user-gesture-required \
    --disable-session-crashed-bubble \
    --disable-features=Translate,OptimizationHints,MediaRouter,LocalNetworkAccessChecks,BlockInsecurePrivateNetworkRequests \
    --check-for-update-interval=31536000 \
    --password-store=basic \
    --disable-renderer-accessibility \
    --disable-background-networking \
    --disable-component-update \
    --disable-pinch \
    --overscroll-history-navigation=0 \
    --touch-events=enabled \
    --disable-dev-shm-usage \
    $GPU_FLAGS \
    --renderer-process-limit=1 \
    --disable-sync \
    --disable-extensions \
    --no-first-run \
    --js-flags="--max-old-space-size=384" \
    --disk-cache-size=1 \
    --media-cache-size=1 \
    --enable-features=OverlayScrollbar,TouchEvents \
    --ozone-platform-hint=auto \
    --log-level=3 \
    --app="${KIOSK_URL}"

  echo "Chromium exited. Restarting in 2 seconds..."
  sleep 2
done
EOF

chmod +x /root/.xinitrc

# 5. Start Xorg session with no cursor
echo "Starting Xorg Display Server..."
exec xinit /root/.xinitrc -- -nocursor -depth 24
