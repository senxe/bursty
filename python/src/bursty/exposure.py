"""Set the phone dose camera's exposure without a person: aim the peak at 30-60 %.

The "peak" is what the app shows under Adjust: the brightest pixel of the
region, as a share of the range from the black level to full scale. A peak in
30-60 % leaves room for the dye to brighten the picture without saturating.

:func:`auto_expose` measures the peak over a few fresh frames, scales the
shutter (and, only when the shutter is already as long as the frame rate allows,
the ISO), locks the new values with ``POST /lock`` and measures again, until the
peak is in range. It refuses to touch anything while the controls are locked on
the phone. Run it with the picture as it will be at rest, before the first puff.
"""

from __future__ import annotations

import contextlib
import http.client
import json
import math
import time
import urllib.parse
from dataclasses import dataclass, field
from typing import Any

from .camera import API_VERSION, APP_NAME, IPhoneCameraError

PEAK_LOW = 0.30
PEAK_HIGH = 0.60
PEAK_TARGET = 0.45
_MAX_STEP = 8.0  # never change the exposure by more than this factor at once


class ControlsLockedError(IPhoneCameraError):
    """The controls are locked on the phone, so nothing may be changed."""


class PhoneClient:
    """Plain requests to the app: ``GET`` and ``POST`` with JSON, frames by their headers.

    One connection is kept open and reused, like :class:`IPhoneFrameSource`.
    """

    def __init__(self, base_url: str, *, timeout_s: float = 3.0) -> None:
        parts = urllib.parse.urlsplit(base_url)
        try:
            port = parts.port
        except ValueError:
            port = -1
        if parts.scheme != "http" or not parts.hostname or port == -1:
            raise ValueError(f"the phone address must look like http://192.168.1.23:8080, got {base_url!r}")
        self.base_url = base_url.rstrip("/")
        self.timeout_s = timeout_s
        self._address = (urllib.parse.unquote(parts.hostname), port or 80)
        self._prefix = parts.path.rstrip("/")
        self._connection: http.client.HTTPConnection | None = None

    def close(self) -> None:
        if self._connection is not None:
            self._connection.close()
            self._connection = None

    def _exchange(self, method: str, path: str, body: bytes | None, timeout_s: float) -> tuple[int, bytes, Any]:
        for last_try in (False, True):
            reused = self._connection is not None
            try:
                if self._connection is None:
                    self._connection = http.client.HTTPConnection(*self._address, timeout=timeout_s)
                elif self._connection.sock is not None:
                    self._connection.sock.settimeout(timeout_s)
                headers = {"Content-Type": "application/json"} if body is not None else {}
                self._connection.request(method, self._prefix + path, body=body, headers=headers)
                response = self._connection.getresponse()
                data = response.read()
                if response.will_close:
                    self.close()
                return response.status, data, response.headers
            except (http.client.RemoteDisconnected, ConnectionResetError, BrokenPipeError) as exc:
                self.close()
                if last_try or not reused:
                    raise IPhoneCameraError(f"the connection to the phone at {self.base_url} broke: {exc!r}") from exc
            except TimeoutError as exc:
                self.close()
                raise IPhoneCameraError(f"the phone at {self.base_url} did not answer within {timeout_s:g} s") from exc
            except (http.client.HTTPException, OSError) as exc:
                self.close()
                raise IPhoneCameraError(
                    f"could not talk to the phone at {self.base_url} ({exc}): is the app open and in front?"
                ) from exc
        raise IPhoneCameraError(f"no answer from the phone at {self.base_url}")

    def _json(
        self, method: str, path: str, payload: dict[str, Any] | None = None, *, is_status: bool = True
    ) -> dict[str, Any]:
        body = None if payload is None else json.dumps(payload).encode()
        code, data, _ = self._exchange(method, path, body, self.timeout_s)
        try:
            reply = json.loads(data)
        except ValueError as exc:
            raise IPhoneCameraError(f"{self.base_url}{path} did not return JSON: is it the dose-camera app?") from exc
        if code != 200:
            detail = reply.get("error", reply) if isinstance(reply, dict) else reply
            if code == 423:
                raise ControlsLockedError(f"the phone refused {path}: {detail}")
            raise IPhoneCameraError(f"the phone refused {path} (HTTP {code}): {detail}")
        if not isinstance(reply, dict):
            raise IPhoneCameraError(f"{self.base_url}{path} did not return a JSON object")
        if not is_status:
            return reply
        if reply.get("app") != APP_NAME:
            raise IPhoneCameraError(f"{self.base_url} is not the Senxe dose-camera app")
        if reply.get("api_version") != API_VERSION:
            raise IPhoneCameraError(
                f"the app speaks API version {reply.get('api_version')}, this code speaks {API_VERSION}: "
                "reinstall the app from this repository"
            )
        return reply

    def status(self) -> dict[str, Any]:
        return self._json("GET", "/status")

    def lock(self, **settings: Any) -> dict[str, Any]:
        """``POST /lock``: set and lock the given values; returns the new status."""

        return self._json("POST", "/lock", settings)

    def autofocus(self) -> dict[str, Any]:
        """``POST /autofocus``: focusing has started when this returns; see :meth:`wait_for_focus`."""

        return self._json("POST", "/autofocus")

    def set_controls_locked(self, locked: bool) -> dict[str, Any]:
        """``POST /controls``: the same switch as on the phone."""

        return self._json("POST", "/controls", {"locked": locked})

    # --- presets: named settings, region included, kept on the phone -----------

    def presets(self) -> list[dict[str, Any]]:
        """``GET /presets``: the built-in ``default`` first, then the saved ones."""

        return list(self._json("GET", "/presets", is_status=False)["presets"])

    def save_preset(self, name: str | None = None) -> dict[str, Any]:
        """Save the settings in force as a new preset; without a name it is "Preset N"."""

        return self._json("POST", "/presets", {} if name is None else {"name": name}, is_status=False)

    def apply_preset(self, preset: str) -> dict[str, Any]:
        """Set and lock a preset's values, found by id or by name; returns the new status."""

        return self._json("POST", "/presets/apply", {"preset": preset})

    def rename_preset(self, preset_id: str, name: str) -> dict[str, Any]:
        return self._json("POST", "/presets/rename", {"id": preset_id, "name": name}, is_status=False)

    def delete_preset(self, preset_id: str) -> None:
        self._json("POST", "/presets/delete", {"id": preset_id}, is_status=False)

    def wait_for_focus(self, timeout_s: float = 6.0) -> dict[str, Any]:
        deadline = time.monotonic() + timeout_s
        while True:
            status = self.status()
            focus = status["focus"]
            if focus["locked"] and not focus["adjusting"]:
                return status
            if time.monotonic() >= deadline:
                raise IPhoneCameraError(f"focus did not lock within {timeout_s:g} s (mode {focus['mode']})")
            time.sleep(0.2)

    def frame_header(self, after: int | None) -> dict[str, str]:
        """The X-Frame-* headers of the next frame after ``after``; the pixels are not kept."""

        query = f"?timeout_ms={int(self.timeout_s * 1000)}" + ("" if after is None else f"&after={after}")
        code, data, headers = self._exchange("GET", "/frame" + query, None, self.timeout_s + 2.0)
        if code != 200:
            detail = data.decode("utf-8", errors="replace").strip()
            with contextlib.suppress(ValueError, KeyError, TypeError):
                detail = json.loads(detail)["error"]
            raise IPhoneCameraError(f"the phone refused /frame (HTTP {code}): {detail}")
        return {name: headers[name] for name in headers if name.lower().startswith("x-")}


@dataclass
class ExposureStep:
    iso: float
    exposure_duration_s: float
    peak: float  # share of full scale
    saturated: bool


@dataclass
class ExposureResult:
    ok: bool
    message: str
    iso: float
    exposure_duration_s: float
    peak: float
    steps: list[ExposureStep] = field(default_factory=list)


def measure_peak(client: PhoneClient, status: dict[str, Any], *, frames: int = 5) -> tuple[float, bool]:
    """The largest peak over ``frames`` frames taken with the settings in ``status``.

    Frames from before the last change, or taken while the camera was still
    settling, are skipped.
    """

    revision = int(status["settings_revision"])
    black = float(status["black_level"])
    white = float(status["white_level"])
    saturation = float(status["saturation_level"])
    last = status.get("last_frame")
    after: int | None = int(last["index"]) if last else None
    highest = 0.0
    counted = 0
    for _ in range(frames + 60):  # two seconds of frames at most to settle
        headers = client.frame_header(after)
        try:
            after = int(headers["X-Frame-Index"])
            frame_revision = int(headers["X-Settings-Revision"])
            maximum = float(headers["X-Frame-Max"])
        except (KeyError, ValueError) as exc:
            raise IPhoneCameraError("the frame from the phone is missing its X-Frame-* headers") from exc
        if frame_revision > revision:
            raise IPhoneCameraError("a setting was changed on the phone while the exposure was being set")
        if frame_revision < revision or headers.get("X-Camera-Locked") != "1":
            continue
        highest = max(highest, maximum)
        counted += 1
        if counted >= frames:
            break
    if counted < frames:
        raise IPhoneCameraError("the camera did not settle after the exposure was changed")
    return (highest - black) / (white - black), highest >= saturation


def next_exposure(iso: float, duration_s: float, factor: float, limits: dict[str, Any]) -> tuple[float, float]:
    """Scale the exposure by ``factor``: the shutter first, the ISO only beyond the longest shutter.

    A low ISO keeps the noise down, so the ISO is brought back to its lowest as
    far as the shutter can make up for it.
    """

    min_iso, max_iso = float(limits["min_iso"]), float(limits["max_iso"])
    min_s, max_s = float(limits["min_exposure_duration_s"]), float(limits["max_exposure_duration_s"])
    total = iso * duration_s * factor
    new_iso = min_iso
    new_s = total / new_iso
    if new_s > max_s:
        new_s = max_s
        new_iso = min(max_iso, total / max_s)
    new_s = min(max_s, max(min_s, new_s))
    # Not rounded: a value rounded up past a limit would be refused by the phone.
    return min(max_iso, max(min_iso, new_iso)), new_s


def auto_expose(
    client: PhoneClient,
    *,
    target: float = PEAK_TARGET,
    low: float = PEAK_LOW,
    high: float = PEAK_HIGH,
    frames: int = 5,
    max_steps: int = 8,
) -> ExposureResult:
    """Change the shutter and ISO until the peak is between ``low`` and ``high``.

    Raises :class:`ControlsLockedError` while the controls are locked on the
    phone; nothing is changed then.
    """

    status = client.status()
    if status.get("controls_locked"):
        raise ControlsLockedError(
            "the controls are locked on the phone, so the exposure was not changed: unlock them there first"
        )
    limits = status["limits"]
    steps: list[ExposureStep] = []
    for _ in range(max_steps + 1):
        iso = float(status["exposure"]["iso"])
        duration = float(status["exposure"]["duration_s"])
        peak, saturated = measure_peak(client, status, frames=frames)
        steps.append(ExposureStep(iso, duration, peak, saturated))
        if low <= peak <= high and not saturated:
            return ExposureResult(True, f"peak {peak * 100:.0f} %", iso, duration, peak, steps)
        if len(steps) > max_steps:
            break
        if saturated:
            factor = 1.0 / _MAX_STEP  # the true peak is unknown above saturation: step down hard
        elif peak <= 0.002:
            factor = _MAX_STEP
        else:
            factor = min(_MAX_STEP, max(1.0 / _MAX_STEP, target / peak))
        new_iso, new_duration = next_exposure(iso, duration, factor, limits)
        if math.isclose(new_iso * new_duration, iso * duration, rel_tol=0.01):
            what = (
                "too dark even at the longest shutter and highest ISO"
                if factor > 1
                else ("too bright even at the shortest shutter and lowest ISO")
            )
            return ExposureResult(False, f"peak {peak * 100:.0f} %: {what}", iso, duration, peak, steps)
        status = client.lock(iso=new_iso, exposure_duration_s=new_duration)
    last = steps[-1]
    return ExposureResult(
        False,
        f"peak still {last.peak * 100:.0f} % after {max_steps} changes: is the light flickering or moving?",
        last.iso,
        last.exposure_duration_s,
        last.peak,
        steps,
    )
