"""Check the phone before a run: is it reachable, locked, and not saturated?

    bursty-check http://<phone-ip>:8080

The address is the one the Bursty app shows on the phone (Adjust, Connection).
This only reads the camera; it changes nothing. Exit status 0 means the camera
can be used as it is, 2 means it cannot and the last line says why.
"""

from __future__ import annotations

import argparse
import time

import numpy as np

from bursty.camera import IPhoneCameraError, camera_record, iphone_frame_source


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("base_url", help="the address the app shows, e.g. http://192.168.1.23:8080")
    parser.add_argument("--frames", type=int, default=10, help="how many frames to fetch")
    args = parser.parse_args(argv)
    try:
        grab = iphone_frame_source(args.base_url)
        record = camera_record(grab.status)
        print(f"connected: {record['device_model']}, everything locked")
        print(f"  ISO {record['iso']:g}, shutter {record['exposure_duration_s'] * 1000:.2f} ms")
        print(f"  white balance gains {record['white_balance_gains']}, lens position {record['lens_position']:.3f}")
        print(f"  region {record['crop']}")
        print("  controls on the phone: " + ("locked" if grab.status.get("controls_locked") else "not locked"))
        repeated = grab.status.get("repeated_frames")
        if repeated:
            print(f"  {repeated} frames were delivered twice by the camera and dropped since the app started")
        expires = grab.status.get("signing_expires_unix_s")
        if expires is not None:
            days = (expires - time.time()) / 86400
            soon = ": install it again soon" if days < 1 else ""
            print(f"  the app's signature runs out in {days:.1f} days{soon}")
        peak = 0
        saturated = 0.0
        times: list[float] = []
        for _ in range(max(1, args.frames)):
            frame = grab()
            peak = max(peak, int(frame.max()))
            saturated = max(saturated, float(np.mean(frame >= grab.saturation_level)))
            if grab.last_frame is not None:
                times.append(grab.last_frame.timestamp_s)
        print(f"fetched {len(times)} frames of {grab.shape[0]} rows x {grab.shape[1]} columns")
        if len(times) > 1:
            print(f"  about {(len(times) - 1) / (times[-1] - times[0]):.1f} frames per second reached this computer")
        share = (peak - grab.black_level) / (grab.white_level - grab.black_level)
        print(f"  brightest pixel {share * 100:.1f} % of full scale; largest saturated share {saturated * 100:.2f} %")
    except IPhoneCameraError as exc:
        print(f"NOT OK: {exc}")
        return 2
    if peak >= grab.saturation_level:
        print("NOT OK: pixels are saturated (95 % of full scale or more): shorten the shutter or lower the ISO")
        return 2
    print("OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
