"""Read frames from an iPhone running the Bursty app: a locked, raw-data light meter.

The app (``ios/`` in this repository) locks exposure, white balance and focus and
serves frames over the local network (Wi-Fi, or the USB cable): the measured
region only, as raw sensor readings. Each value is the sum of the two green
sensor pixels of a 2x2 block, proportional to light above a fixed black level.
:func:`iphone_frame_source` returns a ``grab`` function; each call returns one new
frame as a 2-D ``uint16`` array::

    grab = iphone_frame_source("http://192.168.1.23:8080")
    frame = grab()
    share = (frame.max() - grab.black_level) / (grab.white_level - grab.black_level)

A camera that adjusts itself would cancel out the brightness change being measured,
so nothing here carries on with a camera that is not locked: the check is made once
at start-up and again on every frame.

Check the connection from a terminal with::

    bursty-check http://<phone-ip>:8080
"""

from __future__ import annotations

import contextlib
import http.client
import json
import time
import urllib.parse
from dataclasses import dataclass
from typing import Any

import numpy as np
from numpy.typing import NDArray

APP_NAME = "senxe-dose-camera"
API_VERSION = 4
_MAX_STALE_FRAMES = 30  # one second of frames


class IPhoneCameraError(RuntimeError):
    """The phone camera cannot be used as it is. The message says what to fix."""


@dataclass(frozen=True)
class IPhoneFrameInfo:
    """What the phone said about one frame."""

    index: int  # counts every frame the camera delivered since the app started
    timestamp_s: float  # capture time on the phone's own monotonic clock
    shape: tuple[int, int]  # (rows, columns)
    max_value: int


class IPhoneFrameSource:
    """Fetch frames from the phone. Calling the object returns one new frame.

    Every call returns a frame newer than the last one, as a 2-D ``uint16``
    array (rows, columns). The phone's clock is not the computer's:
    ``last_frame.timestamp_s`` is good for the spacing between frames, not for
    comparing with ``time.monotonic()`` here.

    One connection is kept open and reused: with a new connection for every
    frame a real phone stalled for seconds at a time. A frame that takes longer
    than ``max_frame_wait_s`` to arrive is an error, because a puff could have
    come and gone unseen in the meantime and would read as no dose at all.
    """

    def __init__(
        self,
        base_url: str,
        *,
        timeout_s: float = 3.0,
        settle_timeout_s: float = 3.0,
        max_frame_wait_s: float = 1.0,
        expected_shape: tuple[int, int] | None = None,
    ) -> None:
        parts = urllib.parse.urlsplit(base_url)
        try:
            port = parts.port
        except ValueError:
            port = -1
        if parts.scheme != "http" or not parts.hostname or port == -1:
            raise ValueError(f"the phone address must look like http://192.168.1.23:8080, got {base_url!r}")
        if not timeout_s > 0.0:
            raise ValueError("timeout_s must be positive")
        self.base_url = base_url.rstrip("/")
        self.timeout_s = timeout_s
        self.max_frame_wait_s = max_frame_wait_s
        # http.client goes straight to the phone; a system-wide proxy is never asked.
        # An IPv6 address on the cable carries its interface: fe80::1%25en8.
        self._address = (urllib.parse.unquote(parts.hostname), port or 80)
        self._path_prefix = parts.path.rstrip("/")
        self._connection: http.client.HTTPConnection | None = None
        self.last_frame: IPhoneFrameInfo | None = None

        self.status = self._wait_until_settled(settle_timeout_s)
        self._revision = self.status["settings_revision"]
        #: Values at or above this are saturated.
        self.saturation_level = float(self.status["saturation_level"])
        self.black_level = float(self.status["black_level"])
        self.white_level = float(self.status["white_level"])
        crop = self.status["crop"]
        self.shape: tuple[int, int] = (int(crop["height"]), int(crop["width"]))
        if expected_shape is not None and tuple(expected_shape) != self.shape:
            raise IPhoneCameraError(
                f"the phone sends a region of {self.shape[0]} rows x {self.shape[1]} columns, but "
                f"{expected_shape[0]} x {expected_shape[1]} was expected: change the region in the app or the ROI here"
            )
        last = self.status.get("last_frame")
        self._last_index: int | None = int(last["index"]) if last else None

    # --- talking to the phone -------------------------------------------------

    def close(self) -> None:
        if self._connection is not None:
            self._connection.close()
            self._connection = None

    def _request(self, path: str, *, timeout_s: float) -> tuple[bytes, Any]:
        for last_try in (False, True):
            reused = self._connection is not None
            try:
                return self._exchange(path, timeout_s)
            except (http.client.RemoteDisconnected, ConnectionResetError, BrokenPipeError) as exc:
                self.close()
                # An idle connection may have been closed by the phone in the meantime:
                # ask once more on a fresh one. Nothing was delivered, so nothing is lost.
                if last_try or not reused:
                    raise IPhoneCameraError(f"the connection to the phone at {self.base_url} broke: {exc!r}") from exc
            except TimeoutError as exc:
                self.close()
                raise IPhoneCameraError(self._timeout_message(timeout_s)) from exc
            except (http.client.HTTPException, OSError) as exc:
                self.close()
                raise IPhoneCameraError(f"the connection to the phone at {self.base_url} broke: {exc!r}") from exc
        raise IPhoneCameraError(f"no answer from the phone at {self.base_url}")  # the loop always returns or raises

    def _exchange(self, path: str, timeout_s: float) -> tuple[bytes, Any]:
        connection = self._connection
        if connection is None:
            connection = http.client.HTTPConnection(*self._address, timeout=timeout_s)
            try:
                connection.connect()
            except TimeoutError:
                raise
            except OSError as exc:
                raise IPhoneCameraError(
                    f"could not connect to the phone at {self.base_url} ({exc}): is the app open and in front, is the "
                    "phone on the cable or the same Wi-Fi as this computer, and is the address the one the app shows?"
                ) from exc
            self._connection = connection
        elif connection.sock is not None:
            connection.sock.settimeout(timeout_s)
        connection.request("GET", self._path_prefix + path)
        response = connection.getresponse()
        body = response.read()
        if response.will_close:
            self.close()
        if response.status != 200:
            detail = body.decode("utf-8", errors="replace").strip()
            with contextlib.suppress(ValueError, KeyError, TypeError):
                detail = json.loads(detail)["error"]  # the app's own errors are {"error": "..."}
            raise IPhoneCameraError(f"the phone refused {path} (HTTP {response.status}): {detail}")
        return body, response.headers

    def _timeout_message(self, timeout_s: float) -> str:
        return (
            f"the phone at {self.base_url} did not answer within {timeout_s:g} s: "
            "is the app still open and in front, and the phone still on the cable or the Wi-Fi?"
        )

    def read_status(self) -> dict[str, Any]:
        """Ask the phone for its camera state and refuse anything but this app."""

        body, _ = self._request("/status", timeout_s=self.timeout_s)
        try:
            status = json.loads(body)
        except ValueError as exc:
            raise IPhoneCameraError(f"{self.base_url}/status did not return JSON: is it the dose-camera app?") from exc
        if not isinstance(status, dict) or status.get("app") != APP_NAME:
            raise IPhoneCameraError(f"{self.base_url} is not the Senxe dose-camera app")
        if status.get("api_version") != API_VERSION:
            raise IPhoneCameraError(
                f"the app speaks API version {status.get('api_version')}, this code speaks {API_VERSION}: "
                "reinstall the app from this repository"
            )
        return status

    def _wait_until_settled(self, settle_timeout_s: float) -> dict[str, Any]:
        """Return a status with everything locked, or raise saying what is not.

        Right after a value is set the phone reports ``adjusting`` for a moment
        while the sensor moves to it; that alone is waited out. A part that is
        simply not locked is refused at once.
        """

        deadline = time.monotonic() + settle_timeout_s
        while True:
            status = self.read_status()
            problems = lock_problems(status)
            if not problems:
                return status
            only_adjusting = all(problem.endswith("is still adjusting") for problem in problems)
            if not only_adjusting or time.monotonic() >= deadline:
                raise IPhoneCameraError(
                    "the phone camera is not fully locked, so its frames cannot be used for dose: "
                    + "; ".join(problems)
                )
            time.sleep(0.2)

    # --- frames ---------------------------------------------------------------

    def __call__(self) -> NDArray[np.uint16]:
        # A frame that was already on its way when the settings were last changed
        # still carries the older revision. Such frames come before this run and
        # are skipped; there can only be a few of them.
        for _ in range(_MAX_STALE_FRAMES):
            frame = self._fetch()
            if frame is not None:
                return frame
        raise IPhoneCameraError(
            f"the phone kept sending frames from before its settings were last changed (revision {self._revision})"
        )

    def _fetch(self) -> NDArray[np.uint16] | None:
        """Fetch the next frame, or None if it predates the settings this run started with."""

        timeout_ms = int(self.timeout_s * 1000)
        query = f"?timeout_ms={timeout_ms}"
        if self._last_index is not None:
            query += f"&after={self._last_index}"
        # The phone waits up to timeout_ms for a new frame; allow the network a little on top.
        asked = time.monotonic()
        body, headers = self._request("/frame" + query, timeout_s=self.timeout_s + 2.0)
        waited = time.monotonic() - asked
        try:
            index = int(headers["X-Frame-Index"])
            timestamp_s = float(headers["X-Frame-Timestamp-S"])
            width = int(headers["X-Frame-Width"])
            height = int(headers["X-Frame-Height"])
            revision = int(headers["X-Settings-Revision"])
        except (KeyError, TypeError, ValueError) as exc:
            raise IPhoneCameraError("the frame from the phone is missing its X-Frame-* headers") from exc
        if waited > self.max_frame_wait_s:
            raise IPhoneCameraError(
                f"frame {index} took {waited:.1f} s to arrive (limit {self.max_frame_wait_s:g} s): "
                "a puff could have been missed in that time, so the reading is not used"
            )
        if self._last_index is not None and index <= self._last_index:
            raise IPhoneCameraError(f"the phone sent frame {index} again instead of a newer one")
        self._last_index = index
        if revision < self._revision:
            return None
        if revision > self._revision:
            raise IPhoneCameraError(
                f"frame {index}: a camera setting or the region was changed on the phone after this run started; "
                "frames before and after the change cannot be compared, so start the run again"
            )
        if headers.get("X-Frame-Encoding") != "raw-u16le" or headers.get("X-Frame-Channel") != "green_sum":
            raise IPhoneCameraError("the phone sent a frame that is not raw 16-bit green sensor values")
        if headers.get("X-Camera-Locked") != "1":
            raise IPhoneCameraError(
                f"frame {index}: the phone camera was not locked and settled when this frame was taken; "
                "look at the app (the banner at the top right says what is not locked)"
            )
        if (height, width) != self.shape:
            raise IPhoneCameraError(
                f"frame {index} is {height} rows x {width} columns, but this run started with "
                f"{self.shape[0]} x {self.shape[1]}"
            )
        if len(body) != 2 * width * height:
            raise IPhoneCameraError(
                f"frame {index} should be {2 * width * height} bytes ({width} x {height} x 2) but {len(body)} arrived"
            )
        frame = np.frombuffer(body, dtype="<u2").astype(np.uint16).reshape(height, width)
        self.last_frame = IPhoneFrameInfo(
            index=index, timestamp_s=timestamp_s, shape=(height, width), max_value=int(frame.max())
        )
        return frame


def lock_problems(status: dict[str, Any]) -> list[str]:
    """Everything in a ``/status`` reply that could change the brightness by itself."""

    problems: list[str] = []
    try:
        if not status["running"]:
            problems.append("the camera is not running (is the app in front?)")
        for key, label in (("exposure", "exposure"), ("white_balance", "white balance"), ("focus", "focus")):
            part = status[key]
            if not part["locked"]:
                problems.append(f"{label} is not locked (mode {part['mode']})")
            elif part["adjusting"]:
                problems.append(f"{label} is still adjusting")
        if not status["frame_rate_fixed"]:
            problems.append("the frame rate is not fixed")
        if status["video_hdr"] or status["auto_video_hdr"]:
            problems.append("video HDR is on")
        if status["stabilization"] != "off":
            problems.append("video stabilisation is on")
        if status["torch"]:
            problems.append("the torch is on")
        if (status["channel"], status["encoding"]) != ("green_sum", "raw-u16le"):
            problems.append("the frames are not raw 16-bit green sensor values")
    except (KeyError, TypeError) as exc:
        raise IPhoneCameraError(f"the status from the phone is missing {exc}: reinstall the app") from exc
    return problems


def iphone_frame_source(
    base_url: str,
    *,
    timeout_s: float = 3.0,
    expected_shape: tuple[int, int] | None = None,
) -> IPhoneFrameSource:
    """Return a ``grab`` function for the phone dose-camera app at ``base_url``.

    Raises :class:`IPhoneCameraError` at once if the phone cannot be reached or
    if exposure, white balance or focus is not locked. ``expected_shape`` is
    ``(rows, columns)`` of the region the caller's ROI was made for.
    """

    return IPhoneFrameSource(base_url, timeout_s=timeout_s, expected_shape=expected_shape)


def camera_record(status: dict[str, Any]) -> dict[str, Any]:
    """The locked values worth keeping next to a measurement made with them."""

    return {
        "source": "iphone",
        "device_model": status.get("device_model"),
        "iso": status["exposure"]["iso"],
        "exposure_duration_s": status["exposure"]["duration_s"],
        "white_balance_gains": status["white_balance"]["gains"],
        "lens_position": status["focus"]["lens_position"],
        "frame_rate_fps": status["frame_rate_fps"],
        "black_level": status["black_level"],
        "white_level": status["white_level"],
        "saturation_level": status["saturation_level"],
        "crop": status["crop"],
        "settings_revision": status["settings_revision"],
    }
