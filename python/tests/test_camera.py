"""The computer side of the iPhone dose camera, against a fake phone.

The fake is a local HTTP server that answers like the app in
``apps/dose_camera_ios``: ``/status`` as JSON, ``/frame`` as raw 16-bit
green sensor values with the frame's index and capture time in the headers. No phone, no
camera and no network beyond loopback are involved.
"""

from __future__ import annotations

import copy
import json
import socket
import threading
import time
from collections.abc import Iterator
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any
from urllib.parse import parse_qs, urlsplit

import numpy as np
import pytest

from bursty import IPhoneCameraError, IPhoneFrameSource, camera_record, check, iphone_frame_source
from bursty.camera import lock_problems

WIDTH = 32
HEIGHT = 24
BACKGROUND = 4224 + 20
BLACK, WHITE, SATURATION = 4224, 32766, 31338


def locked_status() -> dict[str, Any]:
    """What the app reports when everything is as it should be."""

    return {
        "app": "senxe-dose-camera",
        "api_version": 4,
        "controls_locked": False,
        "device_model": "iPhone12,8",
        "running": True,
        "exposure": {"mode": "custom", "locked": True, "adjusting": False, "iso": 100.0, "duration_s": 0.008},
        "white_balance": {
            "mode": "locked",
            "locked": True,
            "adjusting": False,
            "gains": {"red": 2.0, "green": 1.0, "blue": 2.0},
        },
        "focus": {"mode": "locked", "locked": True, "adjusting": False, "lens_position": 0.4},
        "frame_rate_fps": 30.0,
        "frame_rate_fixed": True,
        "video_hdr": False,
        "auto_video_hdr": False,
        "stabilization": "off",
        "torch": False,
        "frame_width": 1280,
        "frame_height": 720,
        "crop": {"x": 400, "y": 120, "width": WIDTH, "height": HEIGHT},
        "channel": "green_sum",
        "bit_depth": 15,
        "encoding": "raw-u16le",
        "black_level": BLACK,
        "white_level": WHITE,
        "saturation_level": SATURATION,
        "settings_revision": 3,
        "limits": {},
        "last_frame": None,
    }


class FakePhone:
    """A stand-in for the app. Tests change its attributes to misbehave on purpose."""

    def __init__(self) -> None:
        self.status: dict[str, Any] = locked_status()
        self.status_body: bytes | None = None  # send these bytes instead of the status
        self.statuses_until_settled = 0  # report "adjusting" this many times first
        self.index = 100  # the camera has been running for a while
        self.dye = 0  # brightness added to every pixel, as a puff of dye would
        self.width = WIDTH
        self.height = HEIGHT
        self.header_overrides: dict[str, str | None] = {}
        self.drop_bytes = 0  # send this many bytes fewer than promised
        self.repeat_frames = False  # hand the same frame out again
        self.stalled = False  # the camera stopped delivering frames
        self.delay_s = 0.0  # answer this late
        self.stale_frames: int | None = None  # drop the header overrides after this many frames
        self.hang_up_after_next = False  # close the connection after an answer without announcing it
        self.connections = 0
        self.requests: list[str] = []

        phone = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"  # keeps the connection open, like the app

            def setup(self) -> None:
                phone.connections += 1
                super().setup()

            def log_message(self, format: str, *args: Any) -> None:
                del format, args

            def do_GET(self) -> None:
                phone.requests.append(self.path)
                if phone.delay_s:
                    time.sleep(phone.delay_s)
                try:
                    parts = urlsplit(self.path)
                    if parts.path == "/status":
                        self._status()
                    elif parts.path == "/frame":
                        self._frame(parse_qs(parts.query))
                    else:
                        self._send(404, {"Content-Type": "application/json"}, b'{"error": "no such path"}')
                except OSError:
                    pass  # the client gave up waiting; that is what the timeout tests are for

            def _send(self, code: int, headers: dict[str, str], body: bytes, promised: int | None = None) -> None:
                self.send_response(code)
                for name, value in headers.items():
                    self.send_header(name, value)
                self.send_header("Content-Length", str(len(body) if promised is None else promised))
                self.end_headers()
                self.wfile.write(body)
                if promised is not None and promised != len(body):
                    self.close_connection = True  # a cut-off transfer ends with the connection
                if phone.hang_up_after_next:
                    phone.hang_up_after_next = False
                    self.close_connection = True

            def _status(self) -> None:
                if phone.status_body is not None:
                    self._send(200, {"Content-Type": "application/json"}, phone.status_body)
                    return
                status = copy.deepcopy(phone.status)
                if phone.statuses_until_settled > 0:
                    phone.statuses_until_settled -= 1
                    status["exposure"]["adjusting"] = True
                self._send(200, {"Content-Type": "application/json"}, json.dumps(status).encode())

            def _frame(self, query: dict[str, list[str]]) -> None:
                after = int(query["after"][0]) if "after" in query else None
                if phone.stalled:
                    message = f"no frame newer than {after} within {query['timeout_ms'][0]} ms"
                    self._send(503, {"Content-Type": "application/json"}, json.dumps({"error": message}).encode())
                    return
                if not phone.repeat_frames:
                    phone.index += 1
                body = phone.pixels().tobytes()
                headers: dict[str, str] = {
                    "Content-Type": "application/octet-stream",
                    "X-Frame-Index": str(phone.index),
                    "X-Frame-Timestamp-S": f"{phone.index / 30.0:.6f}",
                    "X-Frame-Width": str(phone.width),
                    "X-Frame-Height": str(phone.height),
                    "X-Frame-Channel": "green_sum",
                    "X-Frame-Encoding": "raw-u16le",
                    "X-Camera-Locked": "1",
                    "X-Settings-Revision": str(phone.status["settings_revision"]),
                }
                for name, value in phone.header_overrides.items():
                    if value is None:
                        headers.pop(name, None)
                    else:
                        headers[name] = value
                if phone.stale_frames is not None:
                    phone.stale_frames -= 1
                    if phone.stale_frames == 0:
                        phone.header_overrides.clear()
                # Promise the full length even when bytes are dropped: that is a cut-off transfer.
                self._send(200, headers, body[: len(body) - phone.drop_bytes], promised=len(body))

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        self._thread = threading.Thread(target=self._server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self._thread.start()
        self.url = f"http://127.0.0.1:{self._server.server_address[1]}"

    def pixels(self) -> np.ndarray:
        """Background plus dye, with a ramp so that a transposed or shifted frame would be noticed."""

        ramp = np.arange(self.width * self.height, dtype=np.int64).reshape(self.height, self.width) % 7
        return np.clip(BACKGROUND + self.dye + ramp, 0, WHITE).astype("<u2")

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=5)


@pytest.fixture
def phone() -> Iterator[FakePhone]:
    fake = FakePhone()
    yield fake
    fake.close()


def unused_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


# --- normal use ---------------------------------------------------------------


def test_grab_returns_new_two_dimensional_green_frames(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    assert grab.shape == (HEIGHT, WIDTH)

    first = grab()
    assert first.dtype == np.uint16 and first.shape == (HEIGHT, WIDTH)
    np.testing.assert_array_equal(first, phone.pixels())
    assert grab.last_frame is not None
    assert grab.last_frame.index == 101 and grab.last_frame.shape == (HEIGHT, WIDTH)
    assert grab.last_frame.timestamp_s == pytest.approx(101 / 30.0)
    assert grab.last_frame.max_value == int(first.max())

    grab()
    assert grab.last_frame.index == 102
    # Each request asks for a frame newer than the one before, so no frame is counted twice.
    assert phone.requests[-2:] == ["/frame?timeout_ms=3000", "/frame?timeout_ms=3000&after=101"]
    first[0, 0] = 0  # the caller owns the array


def test_the_first_frame_must_be_newer_than_the_one_the_status_named(phone: FakePhone) -> None:
    phone.status["last_frame"] = {"index": 100, "timestamp_s": 3.3, "max": 30, "saturated_fraction": 0.0}
    grab = iphone_frame_source(phone.url)
    grab()
    assert phone.requests[-1] == "/frame?timeout_ms=3000&after=100"


def test_one_connection_serves_the_whole_run(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    for _ in range(20):
        grab()
    assert phone.connections == 1


def test_a_connection_closed_while_idle_is_reopened(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    phone.hang_up_after_next = True
    grab()
    time.sleep(0.1)
    grab()
    assert grab.last_frame is not None and grab.last_frame.index == 102
    assert phone.connections == 2


def test_a_frame_that_takes_too_long_is_refused(phone: FakePhone) -> None:
    grab = IPhoneFrameSource(phone.url, max_frame_wait_s=0.2)
    grab()
    phone.delay_s = 0.4
    with pytest.raises(IPhoneCameraError, match=r"took 0\.\d s to arrive"):
        grab()


def test_the_system_proxy_is_not_used_for_the_phone(phone: FakePhone, monkeypatch: pytest.MonkeyPatch) -> None:
    for name in ("http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"):
        monkeypatch.setenv(name, f"http://127.0.0.1:{unused_port()}")
    monkeypatch.delenv("no_proxy", raising=False)
    monkeypatch.delenv("NO_PROXY", raising=False)
    assert iphone_frame_source(phone.url)().shape == (HEIGHT, WIDTH)


def test_camera_record_keeps_the_locked_values(phone: FakePhone) -> None:
    record = camera_record(iphone_frame_source(phone.url).status)
    assert record == {
        "source": "iphone",
        "device_model": "iPhone12,8",
        "iso": 100.0,
        "exposure_duration_s": 0.008,
        "white_balance_gains": {"red": 2.0, "green": 1.0, "blue": 2.0},
        "lens_position": 0.4,
        "frame_rate_fps": 30.0,
        "black_level": BLACK,
        "white_level": WHITE,
        "saturation_level": SATURATION,
        "crop": {"x": 400, "y": 120, "width": WIDTH, "height": HEIGHT},
        "settings_revision": 3,
    }


# --- a camera that is not locked is refused -------------------------------------


@pytest.mark.parametrize(
    ("part", "words"),
    [
        ("exposure", "exposure is not locked"),
        ("white_balance", "white balance is not locked"),
        ("focus", "focus is not locked"),
    ],
)
def test_an_unlocked_camera_is_refused_at_start(phone: FakePhone, part: str, words: str) -> None:
    phone.status[part]["locked"] = False
    phone.status[part]["mode"] = "continuous_auto"
    started = time.monotonic()
    with pytest.raises(IPhoneCameraError, match=words):
        iphone_frame_source(phone.url)
    assert time.monotonic() - started < 1.0  # refused at once, not waited out
    assert "/frame" not in " ".join(phone.requests)  # and no frame was ever fetched


@pytest.mark.parametrize(
    ("change", "words"),
    [
        ({"running": False}, "not running"),
        ({"frame_rate_fixed": False}, "frame rate is not fixed"),
        ({"video_hdr": True}, "HDR"),
        ({"auto_video_hdr": True}, "HDR"),
        ({"stabilization": "on"}, "stabilisation"),
        ({"torch": True}, "torch"),
        ({"encoding": "jpeg"}, "not raw 16-bit"),
        ({"channel": "luma"}, "not raw 16-bit"),
    ],
)
def test_anything_else_that_could_change_brightness_is_refused(
    phone: FakePhone, change: dict[str, Any], words: str
) -> None:
    phone.status.update(change)
    with pytest.raises(IPhoneCameraError, match=words):
        iphone_frame_source(phone.url)


def test_every_unlocked_part_is_named() -> None:
    status = locked_status()
    status["exposure"]["locked"] = False
    status["focus"]["locked"] = False
    assert lock_problems(status) == ["exposure is not locked (mode custom)", "focus is not locked (mode locked)"]
    assert lock_problems(locked_status()) == []


def test_a_camera_still_moving_to_its_values_is_waited_for(phone: FakePhone) -> None:
    phone.statuses_until_settled = 2
    grab = iphone_frame_source(phone.url)
    assert grab.status["exposure"]["adjusting"] is False
    assert phone.requests.count("/status") == 3


def test_a_camera_that_never_settles_is_refused(phone: FakePhone) -> None:
    phone.status["white_balance"]["adjusting"] = True
    with pytest.raises(IPhoneCameraError, match="white balance is still adjusting"):
        IPhoneFrameSource(phone.url, settle_timeout_s=0.3)


def test_a_frame_taken_while_unlocked_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    grab()
    phone.header_overrides["X-Camera-Locked"] = "0"
    with pytest.raises(IPhoneCameraError, match="was not locked and settled when this frame was taken"):
        grab()


def test_frames_already_on_their_way_before_the_last_change_are_skipped(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)  # the status says revision 3
    phone.header_overrides["X-Settings-Revision"] = "2"  # a frame from before that change is still in flight
    phone.stale_frames = 2
    frame = grab()
    assert grab.last_frame is not None and grab.last_frame.index == 103  # 101 and 102 were dropped
    np.testing.assert_array_equal(frame, phone.pixels())


def test_a_phone_that_only_sends_old_frames_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    phone.header_overrides["X-Settings-Revision"] = "2"
    with pytest.raises(IPhoneCameraError, match="from before its settings were last changed"):
        grab()


def test_a_setting_changed_during_the_run_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    grab()
    phone.status["settings_revision"] = 4  # somebody moved a slider on the phone
    with pytest.raises(IPhoneCameraError, match="changed on the phone after this run started"):
        grab()


# --- connection failures ------------------------------------------------------


def test_nothing_listening_is_reported_as_a_connection_failure() -> None:
    url = f"http://127.0.0.1:{unused_port()}"
    with pytest.raises(IPhoneCameraError, match="could not connect to the phone at " + url):
        iphone_frame_source(url)


def test_a_phone_that_does_not_answer_times_out(phone: FakePhone) -> None:
    phone.delay_s = 1.0
    started = time.monotonic()
    with pytest.raises(IPhoneCameraError, match=r"did not answer within 0\.2 s"):
        iphone_frame_source(phone.url, timeout_s=0.2)
    assert time.monotonic() - started < 0.9


def test_a_phone_that_goes_silent_mid_run_times_out(phone: FakePhone) -> None:
    grab = IPhoneFrameSource(phone.url, timeout_s=0.2)
    grab()
    phone.delay_s = 3.0
    started = time.monotonic()
    with pytest.raises(IPhoneCameraError, match="did not answer within"):
        grab()
    assert time.monotonic() - started < 2.9


def test_a_stopped_camera_is_reported_with_the_phones_own_words(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    grab()
    phone.stalled = True  # the app went to the background: no new frames
    with pytest.raises(IPhoneCameraError, match=r"HTTP 503\): no frame newer than 101 within 3000 ms"):
        grab()


def test_a_cut_off_frame_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    phone.drop_bytes = 10
    with pytest.raises(IPhoneCameraError, match="broke"):
        grab()


@pytest.mark.parametrize("url", ["192.168.1.23:8080", "ftp://192.168.1.23", "http://", ""])
def test_the_address_must_be_an_http_url(url: str) -> None:
    with pytest.raises(ValueError, match="must look like http://"):
        iphone_frame_source(url)


def test_the_timeout_must_be_positive(phone: FakePhone) -> None:
    with pytest.raises(ValueError, match="timeout_s"):
        iphone_frame_source(phone.url, timeout_s=0.0)


# --- answers that are not what the app sends ----------------------------------


def test_another_web_server_is_refused(phone: FakePhone) -> None:
    phone.status_body = b"<html>router admin page</html>"
    with pytest.raises(IPhoneCameraError, match="did not return JSON"):
        iphone_frame_source(phone.url)
    phone.status_body = b'{"app": "something-else"}'
    with pytest.raises(IPhoneCameraError, match="is not the Senxe dose-camera app"):
        iphone_frame_source(phone.url)
    phone.status_body = b"[1, 2, 3]"
    with pytest.raises(IPhoneCameraError, match="is not the Senxe dose-camera app"):
        iphone_frame_source(phone.url)


def test_an_app_of_another_version_is_refused(phone: FakePhone) -> None:
    phone.status["api_version"] = 1
    with pytest.raises(IPhoneCameraError, match="API version 1"):
        iphone_frame_source(phone.url)
    phone.status["api_version"] = 4
    del phone.status["focus"]
    with pytest.raises(IPhoneCameraError, match="missing 'focus'"):
        iphone_frame_source(phone.url)


@pytest.mark.parametrize(
    ("overrides", "words"),
    [
        ({"X-Frame-Index": None}, "missing its X-Frame"),
        ({"X-Frame-Width": "wide"}, "missing its X-Frame"),
        ({"X-Frame-Encoding": "jpeg"}, "not raw 16-bit green"),
        ({"X-Frame-Channel": "luma"}, "not raw 16-bit green"),
        ({"X-Frame-Width": str(WIDTH // 2)}, "this run started with"),
    ],
)
def test_a_frame_with_wrong_headers_is_refused(phone: FakePhone, overrides: dict[str, str | None], words: str) -> None:
    grab = iphone_frame_source(phone.url)
    phone.header_overrides.update(overrides)
    with pytest.raises(IPhoneCameraError, match=words):
        grab()


def test_a_frame_with_the_wrong_number_of_bytes_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    phone.height = HEIGHT - 1  # fewer rows on the wire than the headers below claim
    phone.header_overrides["X-Frame-Height"] = str(HEIGHT)
    with pytest.raises(IPhoneCameraError, match=f"should be {2 * WIDTH * HEIGHT} bytes"):
        grab()


def test_the_same_frame_twice_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    grab()
    phone.repeat_frames = True
    with pytest.raises(IPhoneCameraError, match="again instead of a newer one"):
        grab()


def test_an_unknown_path_error_is_passed_on(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    with pytest.raises(IPhoneCameraError, match=r"HTTP 404\): no such path"):
        grab._request("/nothing", timeout_s=1.0)


# --- frame size against the region of interest ----------------------------------


def test_an_expected_frame_size_is_checked_before_any_frame(phone: FakePhone) -> None:
    with pytest.raises(IPhoneCameraError, match=rf"{HEIGHT} rows x {WIDTH} columns, but 480 x 640 was expected"):
        iphone_frame_source(phone.url, expected_shape=(480, 640))
    assert "/frame" not in " ".join(phone.requests)
    assert iphone_frame_source(phone.url, expected_shape=(HEIGHT, WIDTH)).shape == (HEIGHT, WIDTH)


def test_a_region_resized_on_the_phone_mid_run_is_refused(phone: FakePhone) -> None:
    grab = iphone_frame_source(phone.url)
    grab()
    phone.width = WIDTH + 8  # the same revision, to show the size is checked by itself
    with pytest.raises(IPhoneCameraError, match=rf"this run started with {HEIGHT} x {WIDTH}"):
        grab()


# --- recording -------------------------------------------------------------------


# --- the entry-point scripts ----------------------------------------------------


def test_check_script_says_ok_for_a_locked_unsaturated_camera(
    phone: FakePhone, capsys: pytest.CaptureFixture[str]
) -> None:
    assert check.main([phone.url, "--frames", "4"]) == 0
    out = capsys.readouterr().out
    assert "connected: iPhone12,8, everything locked" in out
    assert f"fetched 4 frames of {HEIGHT} rows x {WIDTH} columns" in out
    assert "about 30.0 frames per second" in out
    assert out.rstrip().endswith("OK")


def test_check_script_fails_on_saturation_and_on_an_unlocked_camera(
    phone: FakePhone, capsys: pytest.CaptureFixture[str]
) -> None:
    phone.dye = SATURATION
    assert check.main([phone.url, "--frames", "2"]) == 2
    assert "NOT OK: pixels are saturated" in capsys.readouterr().out
    phone.dye = 0
    phone.status["focus"]["locked"] = False
    assert check.main([phone.url]) == 2
    assert "NOT OK: the phone camera is not fully locked" in capsys.readouterr().out
