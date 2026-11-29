"""
Pi-side agent for kiosk-only installs.

When the Pi only runs the Chromium kiosk and the HomeAuto server lives elsewhere (LXC, VM, ...),
the server cannot scan/pair the Pi's Bluetooth adapter, route the Pi's audio or start screen mirroring (RPiPlay).
This small service runs on the Pi, listens on 127.0.0.1 only and exposes the same /api/bluetooth/* and
/api/pi/rpiplay* endpoints as the server. The web UI detects it (see frontend/js/bt_audio.js) and talks to it instead.

Run: python -m backend.pi_agent   (needs only fastapi, uvicorn, pydantic, pyyaml)
"""
import asyncio
import json
import logging
import os
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Dict

import uvicorn
from fastapi import Body, FastAPI, HTTPException, Request, Response

from backend import pi_control
from backend.bt_audio_manager import BluetoothAudioManager
from backend.config import BluetoothAudioConfig, KodiConfig
from backend.kodi_manager import KodiManager

logger = logging.getLogger("HomeAuto.PiAgent")

PORT = int(os.environ.get("HOMEAUTO_AGENT_PORT", "8765"))
CONFIG_PATH = Path(os.environ.get("HOMEAUTO_AGENT_CONFIG", Path(__file__).resolve().parent.parent / "pi_agent.json"))
# Written by install.sh when Kodi is installed on this kiosk (host/port/user/password of Kodi's own web server)
KODI_CONFIG_PATH = Path(os.environ.get("HOMEAUTO_AGENT_KODI_CONFIG", Path(__file__).resolve().parent.parent / "pi_agent_kodi.json"))
KODI_MISSING = "Kodi is not installed on this kiosk. Re-run ./install.sh --kiosk and answer yes to the Kodi question"


def _load_config() -> BluetoothAudioConfig:
    try:
        return BluetoothAudioConfig(**json.loads(CONFIG_PATH.read_text()))
    except FileNotFoundError:
        return BluetoothAudioConfig()
    except Exception as e:
        logger.warning(f"Ignoring unreadable {CONFIG_PATH}: {e}")
        return BluetoothAudioConfig()


def _save_config():
    CONFIG_PATH.write_text(json.dumps(bt_mgr.config.model_dump(), indent=2))


def _ensure_supervisor():
    """Starts the auto-reconnect loop once a target speaker is known."""
    task = bt_mgr._reconnect_task
    if task is None or task.done():
        bt_mgr.start_background_service()


def _load_kodi_config() -> KodiConfig:
    try:
        return KodiConfig(**{**json.loads(KODI_CONFIG_PATH.read_text()), "enabled": True})
    except FileNotFoundError:
        return KodiConfig(enabled=False)
    except Exception as e:
        logger.warning(f"Ignoring unreadable {KODI_CONFIG_PATH}: {e}")
        return KodiConfig(enabled=False)


bt_mgr = BluetoothAudioManager(_load_config())
kodi_mgr = KodiManager(_load_kodi_config())


@asynccontextmanager
async def lifespan(_: FastAPI):
    bt_mgr.start_background_service()
    yield
    bt_mgr.stop_background_service()


app = FastAPI(title="HomeAuto Pi Agent", lifespan=lifespan)


@app.middleware("http")
async def cors(request: Request, call_next):
    # The page is served by the remote HomeAuto server, so calls to this agent are cross-origin.
    # Access-Control-Allow-Private-Network is required by Chromium for public/private page -> loopback requests.
    response = Response(status_code=204) if request.method == "OPTIONS" else await call_next(request)
    response.headers["Access-Control-Allow-Origin"] = "*"
    response.headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
    response.headers["Access-Control-Allow-Headers"] = "Content-Type"
    response.headers["Access-Control-Allow-Private-Network"] = "true"
    return response


@app.get("/api/health")
async def health():
    return {"agent": True}


@app.get("/api/bluetooth")
async def get_bluetooth_status():
    return await bt_mgr.check_connection_status()


@app.get("/api/bluetooth/scan")
async def scan_bluetooth_devices(seconds: int = 20):
    return await bt_mgr.scan_devices(seconds)


@app.post("/api/bluetooth/connect")
async def connect_bluetooth(payload: Dict[str, str] = Body(...)):
    mac = payload.get("mac")
    if not mac:
        raise HTTPException(status_code=400, detail="MAC address required")
    success = await bt_mgr.connect_device(mac)
    if success:
        bt_mgr.config.enabled = True
        _save_config()
        _ensure_supervisor()
    return {"status": "ok" if success else "failed", "connected": success, "name": bt_mgr.current_device_name}


@app.post("/api/bluetooth/disconnect")
async def disconnect_bluetooth():
    success = await bt_mgr.disconnect_device()
    return {"status": "ok" if success else "failed"}


@app.post("/api/bluetooth/volume")
async def set_bluetooth_volume(payload: Dict[str, int] = Body(...)):
    new_vol = await bt_mgr.set_volume(payload.get("volume", 70))
    bt_mgr.config.default_volume = new_vol
    _save_config()
    return {"volume": new_vol}


@app.post("/api/bluetooth/test-sound")
async def test_bluetooth_sound():
    if bt_mgr.config.target_mac:
        await bt_mgr.switch_to_bluetooth_sink(bt_mgr.config.target_mac)
    res = await bt_mgr.play_test_tone()
    return {"status": "ok" if res.get("success") else "failed", **res}


# ----- Kodi on this kiosk (same endpoints as the server's /api/kodi/*) -----

def _kodi_result(success: bool):
    if success:
        return {"status": "ok"}
    return {"status": "failed", "error": kodi_mgr.last_error or "Kodi did not respond (is anything playing / is Kodi running?)"}


def _require_kodi():
    if not kodi_mgr.config.enabled:
        raise HTTPException(status_code=503, detail=KODI_MISSING)


@app.get("/api/kodi")
async def kodi_status():
    if not kodi_mgr.config.enabled:
        return {"online": False, "playing": False, "item": None, "installed": False}
    return await kodi_mgr.get_status()


@app.post("/api/kodi/play_pause")
async def kodi_play_pause():
    _require_kodi()
    return _kodi_result(await kodi_mgr.play_pause())


@app.post("/api/kodi/stop")
async def kodi_stop():
    _require_kodi()
    return _kodi_result(await kodi_mgr.stop())


@app.post("/api/kodi/input")
async def kodi_input(payload: Dict[str, str] = Body(...)):
    _require_kodi()
    return _kodi_result(await kodi_mgr.send_input(payload.get("action", "")))


@app.post("/api/kodi/launch")
async def kodi_launch():
    _require_kodi()
    return _kodi_result(await kodi_mgr.launch_kodi())


@app.post("/api/kodi/quit")
async def kodi_quit():
    _require_kodi()
    return {"status": "ok" if await kodi_mgr.quit_kodi() else "failed"}


@app.get("/api/pi/rpiplay")
async def rpiplay_status():
    return await asyncio.get_running_loop().run_in_executor(None, pi_control.rpiplay_status)


@app.post("/api/pi/rpiplay/start")
async def rpiplay_start():
    return await asyncio.get_running_loop().run_in_executor(None, pi_control.rpiplay_start)


@app.post("/api/pi/rpiplay/stop")
async def rpiplay_stop():
    return await asyncio.get_running_loop().run_in_executor(None, pi_control.rpiplay_stop)


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    uvicorn.run(app, host="127.0.0.1", port=PORT, log_level="warning")
