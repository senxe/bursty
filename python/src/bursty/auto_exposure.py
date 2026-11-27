"""Set the phone dose camera's shutter and ISO so the peak is 30-60 % of full scale.

    bursty-auto-exposure http://<phone-ip>:8080
    bursty-auto-exposure http://<phone-ip>:8080 --autofocus --lock-controls

Run it with the picture as it will be at rest, before the first puff. It only
changes exposure (and focus with --autofocus), never the region. Nothing is
changed while the controls are locked on the phone. Exit status 0 means the
peak is in range, 2 means it is not and the last line says why. With --json the
last line is a JSON object instead.
"""

from __future__ import annotations

import argparse
import json

from bursty.camera import IPhoneCameraError
from bursty.exposure import ControlsLockedError, PhoneClient, auto_expose


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("base_url", help="the address the app shows, e.g. http://192.168.1.23:8080")
    parser.add_argument("--autofocus", action="store_true", help="focus once on the region first")
    parser.add_argument("--lock-controls", action="store_true", help="lock the phone's controls when done")
    parser.add_argument("--json", action="store_true", help="end with one JSON line instead of OK / NOT OK")
    args = parser.parse_args(argv)

    def finish(ok: bool, message: str, **extra: object) -> int:
        if args.json:
            print(json.dumps({"ok": ok, "message": message, **extra}))
        else:
            print(("OK: " if ok else "NOT OK: ") + message)
        return 0 if ok else 2

    client = PhoneClient(args.base_url)
    try:
        if args.autofocus:
            status = client.status()
            if status.get("controls_locked"):
                raise ControlsLockedError("the controls are locked on the phone: unlock them there first")
            client.autofocus()
            status = client.wait_for_focus()
            print(f"focused: lens position {status['focus']['lens_position']:.3f}")
        result = auto_expose(client)
        for step in result.steps:
            print(
                f"  ISO {step.iso:6.1f}  shutter {step.exposure_duration_s * 1000:7.3f} ms  "
                f"peak {step.peak * 100:5.1f} %" + ("  saturated" if step.saturated else "")
            )
        if result.ok and args.lock_controls:
            client.set_controls_locked(True)
            print("controls locked on the phone")
        return finish(
            result.ok,
            result.message,
            iso=result.iso,
            exposure_duration_s=result.exposure_duration_s,
            peak=round(result.peak, 4),
        )
    except IPhoneCameraError as exc:
        return finish(False, str(exc), controls_locked=isinstance(exc, ControlsLockedError))
    finally:
        client.close()


if __name__ == "__main__":
    raise SystemExit(main())
