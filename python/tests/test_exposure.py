"""Setting the phone camera's exposure by itself, against a fake phone whose
brightness follows ISO x shutter like a real sensor. Loopback only."""

from __future__ import annotations

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any
from urllib.parse import urlsplit

import pytest

from bursty import IPhoneCameraError, auto_exposure
from bursty.exposure import (
    ControlsLockedError,
    PhoneClient,
    auto_expose,
    next_exposure,
)

BLACK, WHITE, SATURATION = 4224, 32766, 31338
LIMITS = {
    "min_iso": 25.0,
    "max_iso": 1600.0,
    "min_exposure_duration_s": 1e-5,
    "max_exposure_duration_s": 1 / 30,
    "max_white_balance_gain": 4.0,
    "frame_width": 2016,
    "frame_height": 1512,
}


class ExposurePhone:
    """Peak = brightness x ISO x shutter, capped at full scale. Frames carry only headers that matter."""

    def __init__(self, brightness: float, *, iso: float = 100.0, duration_s: float = 0.01) -> None:
        self.brightness = brightness  # peak share per ISO-second
        self.iso = iso
        self.duration_s = duration_s
        self.revision = 1
        self.index = 0
        self.controls_locked = False
        self.focus_locked = True
        self.locks: list[dict[str, Any]] = []
        self.unsettled_frames = 0  # frames after a change that are flagged as not yet locked
        self.presets: list[dict[str, Any]] = []
        phone = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:
                del format, args

            def _send(self, code: int, payload: Any, headers: dict[str, str] | None = None, raw: bytes = b"") -> None:
                body = json.dumps(payload).encode() if payload is not None else raw
                self.send_response(code)
                for name, value in (headers or {}).items():
                    self.send_header(name, value)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                parts = urlsplit(self.path)
                if parts.path == "/status":
                    self._send(200, phone.status())
                elif parts.path == "/presets":
                    builtin = {"id": "default", "name": "Default", "settings": {"iso": 100.0}}
                    self._send(200, {"presets": [builtin, *phone.presets]})
                elif parts.path == "/frame":
                    phone.index += 1
                    settled = phone.unsettled_frames <= 0
                    phone.unsettled_frames -= 1
                    self._send(
                        200,
                        None,
                        {
                            "X-Frame-Index": str(phone.index),
                            "X-Frame-Max": str(phone.frame_max()),
                            "X-Settings-Revision": str(phone.revision),
                            "X-Camera-Locked": "1" if settled else "0",
                        },
                        raw=b"\0\0",
                    )
                else:
                    self._send(404, {"error": "no such path"})

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length) or b"{}")
                if self.path in ("/lock", "/autofocus", "/presets", "/presets/apply") and phone.controls_locked:
                    self._send(423, {"error": "the controls are locked on the phone"})
                elif self.path == "/lock":
                    phone.locks.append(body)
                    lim = LIMITS
                    if not lim["min_iso"] <= body["iso"] <= lim["max_iso"] or not (
                        lim["min_exposure_duration_s"] <= body["exposure_duration_s"] <= lim["max_exposure_duration_s"]
                    ):
                        self._send(422, {"error": "outside the limits"})
                        return
                    phone.iso = body["iso"]
                    phone.duration_s = body["exposure_duration_s"]
                    phone.revision += 1
                    phone.unsettled_frames = 3
                    self._send(200, phone.status())
                elif self.path == "/presets":
                    preset = {
                        "id": f"p{len(phone.presets) + 1}",
                        "name": body.get("name") or f"Preset {len(phone.presets) + 1}",
                        "settings": {"iso": phone.iso, "exposure_duration_s": phone.duration_s},
                    }
                    phone.presets.append(preset)
                    self._send(200, preset)
                elif self.path == "/presets/apply":
                    match = [p for p in phone.presets if body["preset"] in (p["id"], p["name"])]
                    if not match:
                        self._send(404, {"error": "no preset"})
                        return
                    phone.iso = match[0]["settings"]["iso"]
                    phone.duration_s = match[0]["settings"]["exposure_duration_s"]
                    phone.revision += 1
                    self._send(200, phone.status())
                elif self.path == "/autofocus":
                    phone.focus_locked = True
                    self._send(200, phone.status())
                elif self.path == "/controls":
                    phone.controls_locked = bool(body["locked"])
                    self._send(200, phone.status())
                else:
                    self._send(404, {"error": "no such path"})

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        threading.Thread(target=self._server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        self.url = f"http://127.0.0.1:{self._server.server_address[1]}"

    def peak(self) -> float:
        return min(1.0, self.brightness * self.iso * self.duration_s)

    def frame_max(self) -> int:
        return round(BLACK + self.peak() * (WHITE - BLACK))

    def status(self) -> dict[str, Any]:
        return {
            "app": "senxe-dose-camera",
            "api_version": 4,
            "controls_locked": self.controls_locked,
            "signing_expires_unix_s": 1_800_000_000.0,
            "exposure": {
                "mode": "custom",
                "locked": True,
                "adjusting": False,
                "iso": self.iso,
                "duration_s": self.duration_s,
            },
            "focus": {"mode": "locked", "locked": self.focus_locked, "adjusting": False, "lens_position": 0.4},
            "black_level": BLACK,
            "white_level": WHITE,
            "saturation_level": SATURATION,
            "settings_revision": self.revision,
            "limits": LIMITS,
            "last_frame": {"index": self.index} if self.index else None,
        }

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()


@pytest.fixture
def make_phone():
    phones: list[ExposurePhone] = []

    def make(brightness: float, **kwargs: Any) -> ExposurePhone:
        phone = ExposurePhone(brightness, **kwargs)
        phones.append(phone)
        return phone

    yield make
    for phone in phones:
        phone.close()


# Reachable peaks run from 25 ISO x 10 us = 2.5e-4 to 1600 ISO x 1/30 s = 53 ISO-seconds.
@pytest.mark.parametrize("brightness", [0.02, 0.1, 30.0, 1500.0])
def test_brings_a_dark_or_bright_picture_into_range(make_phone, brightness: float) -> None:
    phone = make_phone(brightness)
    client = PhoneClient(phone.url)
    result = auto_expose(client)
    client.close()
    assert result.ok, result.message
    assert 0.30 <= phone.peak() <= 0.60
    assert result.peak == pytest.approx(phone.peak(), abs=0.001)
    assert len(result.steps) <= 8


def test_leaves_a_good_exposure_alone(make_phone) -> None:
    phone = make_phone(0.45)  # 0.45 x 100 ISO x 0.01 s = 45 %
    result = auto_expose(PhoneClient(phone.url))
    assert result.ok
    assert phone.locks == []


def test_skips_frames_from_before_the_change_and_while_settling(make_phone) -> None:
    phone = make_phone(5.0)
    result = auto_expose(PhoneClient(phone.url))
    assert result.ok
    # Every step after the first was measured at the values that step reports.
    for step in result.steps[1:]:
        assert step.peak == pytest.approx(min(1.0, 5.0 * step.iso * step.exposure_duration_s), abs=0.001)


def test_saturated_picture_steps_down_hard(make_phone) -> None:
    phone = make_phone(1500.0)
    result = auto_expose(PhoneClient(phone.url))
    assert result.steps[0].saturated
    assert result.ok, result.message


def test_says_when_the_light_is_too_strong_for_any_setting(make_phone) -> None:
    phone = make_phone(100_000.0)
    result = auto_expose(PhoneClient(phone.url))
    assert not result.ok
    assert "too bright" in result.message


def test_refuses_while_the_controls_are_locked(make_phone) -> None:
    phone = make_phone(5.0)
    phone.controls_locked = True
    with pytest.raises(ControlsLockedError, match="locked"):
        auto_expose(PhoneClient(phone.url))
    assert phone.locks == []


def test_says_when_the_light_is_too_weak_for_any_setting(make_phone) -> None:
    phone = make_phone(0.001)
    result = auto_expose(PhoneClient(phone.url))
    assert not result.ok
    assert "too dark" in result.message
    assert phone.iso == LIMITS["max_iso"]
    assert phone.duration_s == LIMITS["max_exposure_duration_s"]


def test_shutter_first_then_iso_and_never_past_a_limit() -> None:
    iso, duration = next_exposure(100.0, 0.01, 0.5, LIMITS)
    assert iso == LIMITS["min_iso"] and duration == pytest.approx(0.02)
    iso, duration = next_exposure(100.0, 0.01, 8.0, LIMITS)
    assert duration == LIMITS["max_exposure_duration_s"] and iso == pytest.approx(240.0)
    iso, duration = next_exposure(1600.0, 1 / 30, 8.0, LIMITS)
    assert (iso, duration) == (LIMITS["max_iso"], LIMITS["max_exposure_duration_s"])
    iso, duration = next_exposure(25.0, 1e-5, 0.1, LIMITS)
    assert (iso, duration) == (LIMITS["min_iso"], LIMITS["min_exposure_duration_s"])


def test_script_focuses_exposes_and_locks_the_controls(make_phone, capsys) -> None:
    phone = make_phone(5.0)
    phone.focus_locked = False
    assert auto_exposure.main([phone.url, "--autofocus", "--lock-controls", "--json"]) == 0
    last = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert last["ok"] is True
    assert 0.30 <= last["peak"] <= 0.60
    assert phone.focus_locked and phone.controls_locked


def test_script_exits_2_and_says_why_when_locked(make_phone, capsys) -> None:
    phone = make_phone(5.0)
    phone.controls_locked = True
    assert auto_exposure.main([phone.url, "--json"]) == 2
    last = json.loads(capsys.readouterr().out.strip().splitlines()[-1])
    assert last == {"ok": False, "message": last["message"], "controls_locked": True}
    assert "locked" in last["message"]


def test_presets_save_list_apply_and_refuse_while_locked(make_phone) -> None:
    phone = make_phone(0.45)
    client = PhoneClient(phone.url)
    saved = client.save_preset("FITC plate")
    assert saved["name"] == "FITC plate"
    assert [p["name"] for p in client.presets()] == ["Default", "FITC plate"]
    phone.iso, phone.duration_s = 400.0, 0.002
    status = client.apply_preset("FITC plate")
    assert status["exposure"]["iso"] == 100.0
    with pytest.raises(IPhoneCameraError, match="HTTP 404"):
        client.apply_preset("nope")
    phone.controls_locked = True
    with pytest.raises(ControlsLockedError):
        client.apply_preset("FITC plate")
