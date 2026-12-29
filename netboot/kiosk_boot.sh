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

# 1. Unmute and initialize ALSA audio
if command -v amixer >/dev/null 2>&1; then
  amixer -q set Master 100% unmute 2>/dev/null || true
  amixer -q set PCM 100% unmute 2>/dev/null || true
  amixer -q set Speaker 100% unmute 2>/dev/null || true
fi

# 2. Wait for Network and HomeAuto Server to be online
echo "Waiting for HomeAuto server at ${SERVER_URL}..."
MAX_TRIES=60
TRIES=0
ONLINE=0

while [ $TRIES -lt $MAX_TRIES ]; do
  if curl -s --max-time 2 "${SERVER_URL}/api/status" >/dev/null 2>&1; then
    echo "✓ HomeAuto server is online and ready!"
    ONLINE=1
    break
  fi
  TRIES=$((TRIES + 1))
  sleep 1
done

if [ $ONLINE -eq 0 ]; then
  echo "WARNING: HomeAuto server at ${SERVER_URL} did not respond within ${MAX_TRIES}s."
  echo "Proceeding with kiosk launch; Chromium will retry automatically."
fi

# 3. Create X11 initialization session script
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

# Supervisor loop: restart Chromium if it crashes or closes
while true; do
  echo "Launching Chromium Touch Kiosk pointing to ${KIOSK_URL}..."

  chromium-browser \
    --kiosk \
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

# 4. Start Xorg session with no cursor
echo "Starting Xorg Display Server..."
exec xinit /root/.xinitrc -- -nocursor -depth 24
