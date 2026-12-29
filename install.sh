#!/usr/bin/env bash
set -e

# ==========================================================
# HomeAuto Platform - Interactive Multi-Scenario Installer
# Target OS: Debian / Ubuntu / Raspberry Pi OS / LXC
# ==========================================================

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USER_NAME="$(whoami)"

# Privilege check
if [ "$EUID" -eq 0 ]; then
  SUDO=""
else
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    echo "Error: sudo is required for non-root users. Please install sudo or run as root."
    exit 1
  fi
fi

# Helper functions for UI
print_header() {
  echo "=========================================================="
  echo "🏡 HomeAuto Platform Installer"
  echo "=========================================================="
}

check_and_setup_usb_target() {
  local target_usb="${USB_INSTALL_TARGET:-}"

  # Auto-detect available mounted USB storage devices if not explicitly specified
  if [ -z "$target_usb" ] && command -v lsblk >/dev/null 2>&1; then
    target_usb="$(lsblk -rpo NAME,TRAN,MOUNTPOINT,SIZE,MODEL 2>/dev/null | awk '$2=="usb" && $3!="" {print $3}' | grep -v '^/boot' | head -n1 || true)"
  fi

  # Fallback search in /media, /run/media, /mnt
  if [ -z "$target_usb" ]; then
    for p in /media/*/* /run/media/*/* /mnt/*; do
      if [ -d "$p" ] && [ "$p" != "/mnt/*" ]; then
        target_usb="$p"
        break
      fi
    done
  fi

  if [ -n "$target_usb" ]; then
    local use_usb="no"
    if [ -n "$USB_FLAG_ENABLED" ]; then
      use_usb="yes"
    elif [ -t 0 ] && [ -z "$NON_INTERACTIVE" ]; then
      echo ""
      echo "💾 USB Storage Device Detected at: ${target_usb}"
      read -r -p "Do you want to install HomeAuto onto this USB drive? [y/N]: " usb_ans
      case "$usb_ans" in
        [Yy]*) use_usb="yes" ;;
      esac
    fi

    if [ "$use_usb" = "yes" ]; then
      local usb_dest="${target_usb}/homeauto"
      echo "==> Preparing installation target on USB drive: ${usb_dest}..."
      mkdir -p "$usb_dest"

      if [ "$CURRENT_DIR" != "$usb_dest" ]; then
        echo "==> Copying HomeAuto files to USB storage..."
        cp -a "$CURRENT_DIR/." "$usb_dest/" 2>/dev/null || rsync -a --exclude 'venv' "$CURRENT_DIR/" "$usb_dest/" 2>/dev/null || true
        if [ "$EUID" -eq 0 ] && [ -n "$USER_NAME" ] && [ "$USER_NAME" != "root" ]; then
          chown -R "$USER_NAME:$USER_NAME" "$usb_dest" 2>/dev/null || true
        fi
        CURRENT_DIR="$usb_dest"
      fi
      echo "✓ Installation target set to USB: ${CURRENT_DIR}"
    fi
  fi
}

install_system_packages() {
  local packages=("$@")
  echo "==> Updating package lists & installing dependencies..."
  $SUDO apt-get update -y
  $SUDO apt-get install -y "${packages[@]}"
}

setup_python_venv() {
  echo "==> Setting up Python virtual environment..."
  cd "$CURRENT_DIR"
  if [ ! -d "venv" ]; then
    python3 -m venv venv
  fi

  source venv/bin/activate
  pip install --upgrade pip
  pip install -r requirements.txt

  # Create default config if missing
  if [ ! -f "config.yaml" ]; then
    echo "==> Creating config.yaml from config.example.yaml..."
    cp config.example.yaml config.yaml
  fi

  # Ensure asset directories exist
  mkdir -p frontend/assets/photos frontend/assets/fireplace
}

setup_port80_permissions() {
  if [ "$EUID" -ne 0 ]; then
    echo "==> Configuring unprivileged port 80 access..."
    echo "net.ipv4.ip_unprivileged_port_start=80" | $SUDO tee /etc/sysctl.d/99-homeauto-port80.conf >/dev/null
    $SUDO sysctl -q --system >/dev/null 2>&1 || true
  fi
}

setup_server_service() {
  echo "==> Setting up HomeAuto Server systemd service..."

  if [ "$EUID" -eq 0 ]; then
    # Root installation (typical in LXC / server) -> system-level service
    cat > /etc/systemd/system/homeauto.service <<EOF
[Unit]
Description=HomeAuto Platform Backend Hub
After=network.target

[Service]
Type=simple
WorkingDirectory=${CURRENT_DIR}
ExecStart=${CURRENT_DIR}/venv/bin/python -m backend.main
Restart=always
RestartSec=3
TimeoutStopSec=5
KillMode=control-group
KillSignal=SIGTERM
SendSIGKILL=yes
FinalKillSignal=SIGKILL
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now homeauto.service
    echo "==> Systemd service 'homeauto.service' enabled and started (system level)."
  else
    # Non-root user installation -> user systemd service with lingering
    loginctl enable-linger "$USER_NAME" 2>/dev/null || true
    USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
    mkdir -p "$USER_SYSTEMD_DIR"

    cat > "$USER_SYSTEMD_DIR/homeauto.service" <<EOF
[Unit]
Description=HomeAuto Platform Backend Hub
After=network.target sound.target pipewire.service wireplumber.service
Wants=pipewire.service wireplumber.service

[Service]
Type=simple
WorkingDirectory=${CURRENT_DIR}
ExecStart=${CURRENT_DIR}/venv/bin/python -m backend.main
Restart=always
RestartSec=3
TimeoutStopSec=5
KillMode=control-group
KillSignal=SIGTERM
SendSIGKILL=yes
FinalKillSignal=SIGKILL
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable --now homeauto.service
    echo "==> User systemd service 'homeauto.service' enabled and started."
  fi
}

setup_zram_swap() {
  if [ "$EUID" -eq 0 ] || [ -n "$SUDO" ]; then
    echo "==> Configuring zram compressed swap..."
    if ! dpkg -s systemd-zram-generator >/dev/null 2>&1 && ! dpkg -s zram-tools >/dev/null 2>&1; then
      $SUDO apt-get install -y systemd-zram-generator >/dev/null 2>&1 || $SUDO apt-get install -y zram-tools >/dev/null 2>&1 || true
    fi
    if dpkg -s systemd-zram-generator >/dev/null 2>&1; then
      printf '[zram0]\nzram-size = ram / 2\ncompression-algorithm = zstd\nswap-priority = 100\n' | $SUDO tee /etc/systemd/zram-generator.conf >/dev/null
      $SUDO systemctl daemon-reload 2>/dev/null || true
      $SUDO systemctl restart systemd-zram-setup@zram0.service 2>/dev/null || true
    fi
    $SUDO sysctl -q vm.swappiness=100 2>/dev/null || true
    echo "vm.swappiness=100" | $SUDO tee /etc/sysctl.d/98-homeauto-swap.conf >/dev/null 2>&1 || true
  fi
}

# Asks (before anything is installed) whether Kodi should be installed on this machine's own display.
# Skip the question with HOMEAUTO_INSTALL_KODI=yes|no (unattended installs). Sets INSTALL_KODI to yes/no.
ask_install_kodi() {
  local default="${1:-no}" hint="[y/N]"
  [ "$default" = "yes" ] && hint="[Y/n]"
  case "${HOMEAUTO_INSTALL_KODI:-}" in
    [Yy]*) INSTALL_KODI="yes"; return 0 ;;
    [Nn]*) INSTALL_KODI="no"; return 0 ;;
  esac
  INSTALL_KODI="$default"
  if [ ! -t 0 ]; then
    echo "==> Not interactive: Kodi install = ${INSTALL_KODI} (set HOMEAUTO_INSTALL_KODI=yes|no to choose)."
    return 0
  fi
  echo ""
  read -r -p "Install Kodi on this device (media center started from the dashboard on this screen)? ${hint}: " answer
  case "$answer" in
    [Yy]*) INSTALL_KODI="yes" ;;
    [Nn]*) INSTALL_KODI="no" ;;
  esac
}

# Kiosk-only: installs Kodi, switches on its web server (JSON-RPC) and tells the Pi agent how to reach it.
setup_local_kodi() {
  echo "==> Installing Kodi for this kiosk..."
  if ! $SUDO apt-get install -y kodi; then
    echo "WARNING: Kodi could not be installed; the dashboard's Kodi page will not work on this kiosk."
    return 0
  fi

  local kodi_port=8080 kodi_user=kodi kodi_pass kodi_cfg="$CURRENT_DIR/pi_agent_kodi.json"
  # Keep the password from a previous install so the agent and Kodi stay in sync
  if [ -f "$kodi_cfg" ]; then
    kodi_pass="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('password',''))" "$kodi_cfg" 2>/dev/null || true)"
  fi
  kodi_pass="${kodi_pass:-$(head -c 12 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 12)}"

  # Kodi reads its web server settings from guisettings.xml; settings missing from the file keep their defaults.
  local kodi_dir="$HOME/.kodi/userdata" gui="$HOME/.kodi/userdata/guisettings.xml"
  mkdir -p "$kodi_dir"
  if [ ! -f "$gui" ]; then
    cat > "$gui" <<EOF
<settings version="2">
    <setting id="services.webserver">true</setting>
    <setting id="services.webserverport">${kodi_port}</setting>
    <setting id="services.webserverauthentication">true</setting>
    <setting id="services.webserverusername">${kodi_user}</setting>
    <setting id="services.webserverpassword">${kodi_pass}</setting>
</settings>
EOF
  else
    # Kodi already ran once: update the settings it wrote (it rewrites the file on exit, so Kodi must not be running)
    pkill -x kodi.bin 2>/dev/null || true
    python3 - "$gui" "$kodi_port" "$kodi_user" "$kodi_pass" <<'PYEOF'
import re, sys
path, port, user, pw = sys.argv[1:5]
wanted = {"services.webserver": "true", "services.webserverport": port, "services.webserverauthentication": "true",
          "services.webserverusername": user, "services.webserverpassword": pw}
xml = open(path).read()
for key, val in wanted.items():
    pat = re.compile(r'(<setting id="%s"[^>]*?)(?:/>|>.*?</setting>)' % re.escape(key), re.S)
    new = lambda m, v=val: re.sub(r'\s+default="true"', "", m.group(1)) + ">" + v + "</setting>"
    if pat.search(xml):
        xml = pat.sub(new, xml, count=1)
    else:
        xml = xml.replace("</settings>", '    <setting id="%s">%s</setting>\n</settings>' % (key, val))
open(path, "w").write(xml)
PYEOF
  fi

  (umask 077; cat > "$kodi_cfg" <<EOF
{"host": "127.0.0.1", "port": ${kodi_port}, "user": "${kodi_user}", "password": "${kodi_pass}", "launch_command": "kodi-standalone"}
EOF
  )
  echo "==> Kodi installed; its web server is set to 127.0.0.1:${kodi_port} (agent settings in pi_agent_kodi.json)."
}

setup_wifi_network() {
  if [ ! -t 0 ] || [ -n "${NON_INTERACTIVE:-}" ]; then
    return 0
  fi

  echo ""
  echo "----------------------------------------------------------"
  echo "📶 Wi-Fi Configuration"
  echo "----------------------------------------------------------"
  read -r -p "Do you want to configure a Wi-Fi connection? [y/N]: " ask_wifi
  case "$ask_wifi" in
    [Yy]*)
      read -r -p "Enter Wi-Fi SSID (Network Name): " wifi_ssid
      if [ -n "$wifi_ssid" ]; then
        read -r -s -p "Enter Wi-Fi Password: " wifi_pass
        echo ""

        if command -v nmcli >/dev/null 2>&1; then
          echo "==> Connecting to Wi-Fi via NetworkManager..."
          $SUDO nmcli device wifi connect "$wifi_ssid" password "$wifi_pass" 2>/dev/null || true
        elif command -v raspi-config >/dev/null 2>&1; then
          echo "==> Configuring Wi-Fi credentials via raspi-config..."
          $SUDO raspi-config nonint do_wifi_ssid_passphrase "$wifi_ssid" "$wifi_pass" 2>/dev/null || true
        elif command -v wpa_passphrase >/dev/null 2>&1; then
          echo "==> Writing /etc/wpa_supplicant/wpa_supplicant.conf..."
          $SUDO mkdir -p /etc/wpa_supplicant
          wpa_passphrase "$wifi_ssid" "$wifi_pass" | $SUDO tee -a /etc/wpa_supplicant/wpa_supplicant.conf >/dev/null
          $SUDO chmod 600 /etc/wpa_supplicant/wpa_supplicant.conf
        fi
        echo "✓ Wi-Fi configuration saved for SSID: ${wifi_ssid}"
      fi
      ;;
  esac
}

setup_pi_agent_service() {
  # Kiosk-only Pi: small local service so the web UI can scan/pair/route the Pi's own Bluetooth speaker
  echo "==> Setting up Pi Bluetooth agent (backend/pi_agent.py)..."
  cd "$CURRENT_DIR"
  if [ ! -d "venv" ]; then
    python3 -m venv venv
  fi
  "$CURRENT_DIR/venv/bin/pip" install --upgrade pip >/dev/null
  # requests: the agent's Kodi support (backend/kodi_manager.py) imports it
  "$CURRENT_DIR/venv/bin/pip" install fastapi "uvicorn[standard]" pydantic pyyaml requests

  if [ "$EUID" -ne 0 ]; then
    loginctl enable-linger "$USER_NAME" 2>/dev/null || true
    USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
    mkdir -p "$USER_SYSTEMD_DIR"
    cat > "$USER_SYSTEMD_DIR/homeauto-agent.service" <<EOF
[Unit]
Description=HomeAuto Pi Bluetooth Agent
After=pipewire.service wireplumber.service
Wants=pipewire.service wireplumber.service

[Service]
Type=simple
WorkingDirectory=${CURRENT_DIR}
ExecStart=${CURRENT_DIR}/venv/bin/python -m backend.pi_agent
Restart=always
RestartSec=3
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable homeauto-agent.service 2>/dev/null || true
    # restart (not just start) so an already-running agent picks up new code / the Kodi settings
    systemctl --user restart homeauto-agent.service 2>/dev/null || true
    echo "==> User systemd service 'homeauto-agent.service' enabled (listens on 127.0.0.1:8765)."
  else
    echo "==> Run as a normal user (not root) to install the agent service; Bluetooth audio needs the user's PipeWire session."
  fi
}

setup_rpiplay() {
  # AirPlay screen mirroring for the dashboard's "Screen Mirroring" button.
  # UxPlay (maintained fork of RPiPlay, GStreamer based) works on current Raspberry Pi OS; the original RPiPlay
  # targets the old Pi graphics stack and is only built as a fallback when UxPlay isn't packaged.
  echo "==> Setting up AirPlay screen mirroring (UxPlay / RPiPlay)..."
  chmod +x "$CURRENT_DIR/rpiplay.sh"

  # mDNS responder (the device is found through Bonjour) + GStreamer for video/audio output
  $SUDO apt-get install -y avahi-daemon gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
    gstreamer1.0-libav gstreamer1.0-alsa gstreamer1.0-gl gstreamer1.0-x || true
  # GTK for the on-screen "Exit mirroring" button (gtk-layer-shell lets it float above the video on Wayland)
  $SUDO apt-get install -y python3-gi gir1.2-gtk-3.0 || true
  $SUDO apt-get install -y gir1.2-gtklayershell-0.1 libgtk-layer-shell0 || true
  $SUDO systemctl enable --now avahi-daemon 2>/dev/null || true

  if ! command -v uxplay >/dev/null 2>&1 && ! $SUDO apt-get install -y uxplay; then
    echo "==> uxplay package not available; trying RPiPlay from source..."
    if ! command -v rpiplay >/dev/null 2>&1 && [ ! -x /usr/local/bin/rpiplay ]; then
      if $SUDO apt-get install -y build-essential cmake git libavahi-compat-libdnssd-dev libplist-dev libssl-dev \
           libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev; then
        local build_dir
        build_dir="$(mktemp -d)"
        if git clone --depth 1 https://github.com/FD-/RPiPlay.git "$build_dir/RPiPlay" \
           && (cd "$build_dir/RPiPlay" && mkdir build && cd build && cmake .. && make -j2 && $SUDO make install); then
          echo "==> RPiPlay built and installed."
        else
          echo "WARNING: no AirPlay receiver could be installed; the Screen Mirroring button will not work."
        fi
        rm -rf "$build_dir"
      else
        echo "WARNING: no AirPlay receiver could be installed; the Screen Mirroring button will not work."
      fi
    fi
  fi

  if [ "$EUID" -ne 0 ]; then
    USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
    mkdir -p "$USER_SYSTEMD_DIR"
    # Conflicts= makes systemd close the kiosk browser while mirroring runs (so the mirrored screen is visible),
    # and ExecStopPost brings the kiosk back when mirroring ends.
    cat > "$USER_SYSTEMD_DIR/homeauto-rpiplay.service" <<EOF
[Unit]
Description=HomeAuto AirPlay screen mirroring (RPiPlay)
After=network-online.target avahi-daemon.service
Conflicts=homeauto-kiosk.service

[Service]
Type=simple
WorkingDirectory=${CURRENT_DIR}
Environment=DISPLAY=:0
Environment=WAYLAND_DISPLAY=wayland-0
ExecStart=${CURRENT_DIR}/rpiplay.sh
ExecStopPost=/usr/bin/systemctl --user start --no-block homeauto-kiosk.service
# The browser is closed while this runs and the screen can't be touched, so always hand the screen back after 30 min
RuntimeMaxSec=1800
Restart=no
TimeoutStopSec=5
KillMode=control-group
EOF
    systemctl --user daemon-reload
    echo "==> User systemd service 'homeauto-rpiplay.service' installed (started by the dashboard button)."
  fi
}

setup_kiosk_service() {
  local server_url="$1"
  echo "==> Setting up Chromium Touchscreen Kiosk..."

  # Memory cap for the browser: tight on a Pi, more room on x86 (Ubuntu's snap Chromium needs more)
  local mem_high="450M" mem_max="550M"
  case "$(uname -m)" in
    arm*|aarch64) ;;
    *) mem_high="900M"; mem_max="1100M" ;;
  esac

  chmod +x "$CURRENT_DIR/kiosk.sh"

  # Save persistent server URL if provided
  if [ -n "$server_url" ]; then
    echo "export HOMEAUTO_SERVER=\"$server_url\"" > "$CURRENT_DIR/.kiosk_env"
    echo "==> Saved Server URL to $CURRENT_DIR/.kiosk_env: $server_url"
  else
    rm -f "$CURRENT_DIR/.kiosk_env"
  fi

  # Install XDG Desktop Autostart entry
  mkdir -p "$HOME/.config/autostart"
  cat > "$HOME/.config/autostart/homeauto-kiosk.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=HomeAuto Kiosk
Comment=15" Touchscreen Dashboard Kiosk
Exec=${CURRENT_DIR}/kiosk.sh
Terminal=false
X-GNOME-Autostart-enabled=true
EOF

  # Install systemd user services for kiosk
  if [ "$EUID" -ne 0 ]; then
    loginctl enable-linger "$USER_NAME" 2>/dev/null || true
    USER_SYSTEMD_DIR="$HOME/.config/systemd/user"
    mkdir -p "$USER_SYSTEMD_DIR"

    cat > "$USER_SYSTEMD_DIR/homeauto-kiosk.service" <<EOF
[Unit]
Description=HomeAuto 15" Touchscreen Chromium Kiosk Display
After=homeauto.service graphical-session.target
Wants=homeauto.service

[Service]
Type=simple
WorkingDirectory=${CURRENT_DIR}
Environment=DISPLAY=:0
Environment=WAYLAND_DISPLAY=wayland-0
ExecStart=${CURRENT_DIR}/kiosk.sh
Restart=always
RestartSec=3
TimeoutStopSec=5
KillMode=control-group
KillSignal=SIGTERM
SendSIGKILL=yes
FinalKillSignal=SIGKILL
MemoryHigh=${mem_high}
MemoryMax=${mem_max}

[Install]
WantedBy=default.target
EOF

    cat > "$USER_SYSTEMD_DIR/homeauto-kiosk-restart.service" <<EOF
[Unit]
Description=Restart HomeAuto kiosk browser to free memory

[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl --user restart homeauto-kiosk.service
EOF

    cat > "$USER_SYSTEMD_DIR/homeauto-kiosk-restart.timer" <<EOF
[Unit]
Description=Nightly HomeAuto kiosk browser restart

[Timer]
OnCalendar=*-*-* 04:00:00
Persistent=false

[Install]
WantedBy=timers.target
EOF

    # The systemd user service launches the kiosk; a second launch from the XDG autostart entry would
    # collide with it (Chromium hands off to the running instance and exits), so drop the autostart entry.
    rm -f "$HOME/.config/autostart/homeauto-kiosk.desktop"

    systemctl --user daemon-reload
    systemctl --user enable --now homeauto-kiosk.service 2>/dev/null || true
    systemctl --user enable --now homeauto-kiosk-restart.timer 2>/dev/null || true
  fi

  setup_rpiplay || echo "WARNING: screen mirroring setup failed; continuing without it."
  setup_zram_swap
}

# Minimal installs (Ubuntu Server, Raspberry Pi OS Lite, ...) have graphical.target but no X server or
# display manager, so Chromium has nothing to draw on and the kiosk service restart-loops with a blank screen.
# Install a bare X11 + openbox session with LightDM autologin when no display manager is present.
setup_minimal_display_session() {
  # Full desktop image: a display manager AND a usable X server/session exist -> nothing to do.
  # (A bare display-manager unit isn't enough: lightdm alone, without Xorg/greeter/session, can't show anything.)
  if { [ -e /etc/systemd/system/display-manager.service ] \
       || systemctl is-enabled display-manager.service >/dev/null 2>&1; } \
     && { command -v Xorg >/dev/null 2>&1 || command -v labwc >/dev/null 2>&1 || command -v wayfire >/dev/null 2>&1; } \
     && [ -n "$(ls /usr/share/xsessions /usr/share/wayland-sessions 2>/dev/null)" ]; then
    return 0
  fi

  # No display hardware (LXC / headless VM) -> a kiosk session is pointless
  if ! ls /sys/class/drm/card*-* >/dev/null 2>&1; then
    echo "==> No display output detected; skipping X11 kiosk session setup."
    return 0
  fi

  if [ "$EUID" -eq 0 ]; then
    echo "WARNING: running as root; skipping LightDM autologin setup (re-run as a normal user to enable it)."
    return 0
  fi

  echo "==> Minimal system detected (no display manager). Installing X11 + openbox + LightDM autologin..."
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    xorg openbox lightdm lightdm-gtk-greeter x11-xserver-utils xdotool unclutter xdg-utils || {
    echo "WARNING: failed to install the X11 session packages; the kiosk will have no display."
    return 0
  }

  $SUDO mkdir -p /etc/lightdm/lightdm.conf.d
  $SUDO tee /etc/lightdm/lightdm.conf.d/50-homeauto-kiosk.conf >/dev/null <<EOF
[Seat:*]
autologin-user=${USER_NAME}
autologin-user-timeout=0
autologin-session=openbox
user-session=openbox
EOF

  $SUDO systemctl set-default graphical.target
  $SUDO systemctl enable lightdm.service
  # Start now so the kiosk service (which retries every few seconds) picks up the display without a reboot
  $SUDO systemctl start --no-block lightdm.service || true
  echo "==> X11 kiosk session configured (autologin as ${USER_NAME}). Reboot if the screen stays blank."
}

# Scenario Implementations

run_scenario_server_only() {
  check_and_setup_usb_target
  echo ""
  echo "📦 Installing Scenario 1: Headless Server Only (LXC / VM / Server)..."
  echo "----------------------------------------------------------"

  # Minimal packages for backend
  local pkgs=(
    python3-pip
    python3-venv
    python3-dev
    ffmpeg
    curl
    git
  )
  install_system_packages "${pkgs[@]}"

  setup_port80_permissions
  setup_python_venv
  setup_server_service

  # Get local IP
  LOCAL_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
  LOCAL_IP="${LOCAL_IP:-<server-ip>}"

  echo ""
  echo "=========================================================="
  echo "🎉 HomeAuto Headless Server Installation Complete!"
  echo "=========================================================="
  echo "Access the web dashboard at: http://${LOCAL_IP}:80"
  echo "API Health Check:            http://${LOCAL_IP}:80/api/status"
  echo ""
  echo "Manage the server service:"
  if [ "$EUID" -eq 0 ]; then
    echo "  systemctl status homeauto.service"
    echo "  systemctl restart homeauto.service"
  else
    echo "  systemctl --user status homeauto.service"
    echo "  systemctl --user restart homeauto.service"
  fi
  echo "=========================================================="
}

run_scenario_kiosk_only() {
  check_and_setup_usb_target
  local server_url="$1"

  echo ""
  echo "📺 Installing Scenario 2: Remote Touchscreen Kiosk Only (Raspberry Pi)..."
  echo "----------------------------------------------------------"

  if [ -z "$server_url" ]; then
    echo ""
    echo "Enter the URL of your remote HomeAuto Server (e.g. running on LXC container):"
    read -r -p "Server URL [http://192.168.1.100:80]: " input_url
    input_url="${input_url:-http://192.168.1.100:80}"
    # Ensure scheme
    if [[ ! "$input_url" =~ ^https?:// ]]; then
      input_url="http://${input_url}"
    fi
    server_url="${input_url%/}"
  fi

  ask_install_kodi

  echo "==> Configuring Kiosk to connect to: $server_url"

  # Kiosk display packages
  $SUDO apt-get update -y
  $SUDO apt-get install -y \
    chromium-browser \
    xdotool \
    unclutter \
    curl \
    git || $SUDO apt-get install -y chromium xdotool unclutter curl git

  # xset (DPMS screen on/off + blanking) for x86 PCs / thin clients; harmless on a Pi
  $SUDO apt-get install -y x11-xserver-utils || true

  # Bluetooth audio packages for the local speaker on the Pi
  $SUDO apt-get install -y python3-venv bluez libspa-0.2-bluetooth pulseaudio-utils || true
  $SUDO apt-get install -y pipewire-audio wireplumber || $SUDO apt-get install -y pulseaudio pulseaudio-module-bluetooth || true
  if [ "$EUID" -ne 0 ]; then
    $SUDO usermod -a -G bluetooth,audio "$USER_NAME" 2>/dev/null || true
  fi

  if [ "$INSTALL_KODI" = "yes" ]; then
    setup_local_kodi
  fi

  setup_wifi_network
  setup_pi_agent_service
  setup_minimal_display_session
  setup_kiosk_service "$server_url"

  echo ""
  echo "=========================================================="
  echo "🎉 HomeAuto Remote Kiosk Installation Complete!"
  echo "=========================================================="
  echo "Target Server URL: $server_url"
  echo ""
  echo "To launch Kiosk manually:"
  echo "  ./kiosk.sh"
  echo ""
  echo "Manage Kiosk service:"
  echo "  systemctl --user status homeauto-kiosk.service"
  echo "  systemctl --user restart homeauto-kiosk.service"
  echo "=========================================================="
}

run_scenario_all_in_one() {
  check_and_setup_usb_target
  echo ""
  echo "🚀 Installing Scenario 3: All-in-One Standalone (Server + Kiosk on Raspberry Pi)..."
  echo "----------------------------------------------------------"

  ask_install_kodi yes

  # All packages
  local pkgs=(
    python3-pip
    python3-venv
    python3-dev
    mpv
    ffmpeg
    chromium-browser
    bluez
    libspa-0.2-bluetooth
    pulseaudio-utils
    xdotool
    unclutter
    git
    curl
  )
  install_system_packages "${pkgs[@]}" || {
    # Fallback for systems where chromium-browser is named chromium
    $SUDO apt-get install -y chromium || true
  }

  if [ "$INSTALL_KODI" = "yes" ]; then
    $SUDO apt-get install -y kodi || echo "WARNING: Kodi could not be installed."
  fi

  $SUDO apt-get install -y pipewire-audio wireplumber || $SUDO apt-get install -y pulseaudio pulseaudio-module-bluetooth || true

  setup_port80_permissions
  setup_python_venv
  setup_server_service
  setup_wifi_network
  setup_minimal_display_session
  setup_kiosk_service ""

  if [ "$EUID" -ne 0 ]; then
    $SUDO usermod -a -G bluetooth,audio "$USER_NAME" 2>/dev/null || true
  fi

  echo ""
  echo "=========================================================="
  echo "🎉 HomeAuto All-in-One Installation Complete!"
  echo "=========================================================="
  echo "Local Dashboard: http://localhost:80"
  echo ""
  echo "Manage services:"
  echo "  systemctl --user status homeauto.service"
  echo "  systemctl --user status homeauto-kiosk.service"
  echo "=========================================================="
}

# CLI Argument Parsing
print_header

# Check for USB flag in arguments
for arg in "$@"; do
  if [ "$arg" = "--usb" ]; then
    USB_FLAG_ENABLED=1
  fi
done

if [ "$1" = "--server" ] || [ "$1" = "-s" ] || [ "$1" = "1" ]; then
  run_scenario_server_only
  exit 0
elif [ "$1" = "--kiosk" ] || [ "$1" = "-k" ] || [ "$1" = "2" ]; then
  run_scenario_kiosk_only "$2"
  exit 0
elif [ "$1" = "--all" ] || [ "$1" = "-a" ] || [ "$1" = "3" ]; then
  run_scenario_all_in_one
  exit 0
elif [ "$1" = "--pxe" ] || [ "$1" = "--pxe-server" ] || [ "$1" = "4" ]; then
  exec "$CURRENT_DIR/netboot/setup_pxe_server.sh" "$2" "$3"
elif [ "$1" = "--usb-kiosk" ] || [ "$1" = "5" ]; then
  exec "$CURRENT_DIR/netboot/install_to_usb.sh"
elif [ "$1" = "--help" ] || [ "$1" = "-h" ]; then
  echo "Usage: ./install.sh [OPTION] [SERVER_URL] [--usb]"
  echo ""
  echo "Options:"
  echo "  --server, -s, 1         Install Headless Server only (LXC / VM / Server)"
  echo "  --kiosk,  -k, 2 [URL]   Install Touchscreen Kiosk only (Raspberry Pi)"
  echo "  --all,    -a, 3         Install All-in-One Standalone (Server + Kiosk on Pi)"
  echo "  --pxe,          4 [URL] Setup Network Boot (PXE) Server for Thin Clients"
  echo "  --usb-kiosk,    5       Install Kiosk OS directly to an attached USB Drive"
  echo "  --usb                   Automatically install onto detected USB storage"
  echo "  --help,   -h            Show this help message"
  echo ""
  echo "If no options are given, an interactive selection menu will be displayed."
  exit 0
fi

# Interactive Menu
echo "Please select your installation scenario:"
echo ""
echo "  1) 📦 Headless Server ONLY (LXC container, Proxmox, VM, NAS, PC)"
echo "        • Installs Python backend, FastAPI, and media APIs"
echo "        • No GUI / Chromium / Kiosk installed"
echo "        • Runs as a background systemd service"
echo ""
echo "  2) 📺 Remote Touchscreen Kiosk ONLY (Raspberry Pi display)"
echo "        • Installs Chromium kiosk display & autostart"
echo "        • Connects over HTTP to your remote HomeAuto Server"
echo "        • No backend server running on this device"
echo ""
echo "  3) 🚀 All-in-One Standalone (Server + Kiosk on Raspberry Pi)"
echo "        • Installs both Backend Server and Local Touchscreen Display"
echo "        • Configures Kodi, Bluetooth Audio, and Kiosk autostart"
echo ""
echo "  4) 🌐 Setup Network Boot (PXE) Server for Thin Clients"
echo "        • Sets up PXE/TFTP/HTTP netboot to boot thin clients over LAN"
echo "        • Supports Diskless RAM Boot & Direct USB Installation via PXE"
echo ""
echo "  5) 💾 Install Kiosk OS to USB Drive"
echo "        • Formats and installs standalone bootable Kiosk OS to USB drive"
echo ""
echo "  6) ❌ Exit"
echo ""

while true; do
  read -r -p "Enter choice [1-6]: " choice
  case "$choice" in
    1)
      run_scenario_server_only
      break
      ;;
    2)
      run_scenario_kiosk_only
      break
      ;;
    3)
      run_scenario_all_in_one
      break
      ;;
    4)
      exec "$CURRENT_DIR/netboot/setup_pxe_server.sh"
      ;;
    5)
      exec "$CURRENT_DIR/netboot/install_to_usb.sh"
      ;;
    6|q|Q)
      echo "Installation cancelled."
      exit 0
      ;;
    *)
      echo "Invalid choice. Please select 1, 2, 3, 4, 5, or 6."
      ;;
  esac
done
