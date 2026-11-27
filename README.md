<p align="center"><img src="docs/icon.png" width="128" alt="Bursty icon"></p>

# Bursty

**An old iPhone as a locked, raw-data light meter that a computer, or an AI agent, drives.**

Bursty turns an iPhone into a measuring camera for the lab bench: it locks exposure,
white balance and focus, reads the **raw Bayer sensor values** of one region of the
picture (linear in light, no tone mapping, no compression), and serves them over a
small local HTTP API. Every frame says whether the camera was locked when it was
exposed, so the computer can refuse anything that is not a clean measurement.

It was built at [Senxe](https://senxe.co) to measure fluorescent dye doses in a lab
automation rig. It works for any "how bright did this spot get?" measurement:
fluorescence, colorimetry, turbidity, light pulses.

> **Status:** early. Tested on one **iPhone SE (2nd generation)** running iOS 27.2.
> Not yet validated in a published experiment. Other iPhones should work if their
> back wide camera offers Bayer RAW, but their levels and limits have not been measured.

## What makes it a measuring instrument

- **Locked, and proven locked per frame.** Exposure (ISO and shutter), white balance and
  focus are locked; video HDR, stabilisation and the torch are off; the frame rate is fixed.
  Each frame carries `X-Camera-Locked` and `X-Settings-Revision`, judged by when the frame was
  *exposed*, not when it arrived.
- **No stale or repeated frames.** Zero-shutter-lag is disabled, frames exposed before a
  settings change are flagged, and frames the camera delivers twice are dropped
  (`repeated_frames` in `/status`).
- **Raw numbers with their scale.** Each value is the sum of the two green pixels of a 2x2
  Bayer block. `/status` reports `black_level`, `white_level` and `saturation_level`.
  On the SE 2 the sensor was measured to clip at 99.8 % of the declared white level; the
  app flags saturation at 95 %.
- **Only the region you need.** A crop (ROI) is set on the phone or over the API; only those
  pixels are sent, so a computer can poll at the camera's frame rate.
- **Made for automation and agents.** Machine-readable status, refusal with clear messages
  instead of silent clamping, an on-phone controls lock that the API respects (HTTP 423),
  remote autofocus, named presets, an auto-exposure script, and scripts that exit 0 / 2 with
  a one-line verdict (`--json` available).

## Layout

| Folder | What | Licence |
|---|---|---|
| `ios/` | The iPhone app (SwiftUI + AVFoundation) and `DoseCameraCore`, a Swift package with the HTTP server, router, frame store and a Mac simulator | GPL-3.0 |
| `python/` | `bursty`, the Python client, `bursty-check` and `bursty-auto-exposure` | Apache-2.0 |

Internal code names still say `DoseCamera`; the API's app id is `senxe-dose-camera`.

## Install the app

You need a Mac with Xcode and an iPhone with a cable.

1. Open `ios/DoseCamera.xcodeproj` in Xcode.
2. Select the DoseCamera target → Signing & Capabilities → choose your own team
   (a free Apple ID works; its signature lasts 7 days, then reinstall).
3. Pick your iPhone as the destination and run with the **Release** configuration
   (Debug is noticeably slower).
4. On the phone, allow camera and local-network access when asked. Keep the app in front:
   iOS stops the camera in the background.

## Try it without a phone

```
cd ios/DoseCameraCore
swift run dose-camera-sim 8080        # same API, synthetic frames
```

## Use it from a computer

```
pip install -e ./python
bursty-check http://<phone-address>:8080
bursty-auto-exposure http://<phone-address>:8080 --autofocus --lock-controls
```

The phone shows its addresses under **Adjust → Connection** (Wi-Fi, and the cable).
`GET /` on the phone prints the API summary below.

## API (version 4)

| Route | Does |
|---|---|
| `GET /status` | Camera state as JSON: locks, ISO, shutter, white balance, focus, crop, levels, limits, `controls_locked`, `signing_expires_unix_s`, `repeated_frames`, last frame |
| `POST /lock` | Set and lock any of `iso`, `exposure_duration_s`, `white_balance_gains {red, green, blue}`, `lens_position`, `crop {x, y, width, height}`. Values the device cannot reach are refused, not clamped |
| `POST /autofocus` | Focus once on the crop, then lock the lens; poll `/status` until `focus.locked` |
| `POST /controls` | `{"locked": true\|false}`: the on-phone controls lock. While locked, every change answers 423 |
| `GET /presets`, `POST /presets`, `POST /presets/apply`, `/rename`, `/delete` | Named settings, region included |
| `GET /frame?after=N&timeout_ms=M` | The next frame after index N: raw `uint16` little-endian, row by row, with `X-Frame-*` headers (index, capture time, size, max, saturated share, lock flag, settings revision) |

## Calibrate your own phone

Sensors differ between models and between individual phones. Before trusting numbers:
measure the dark level with the lens covered, check linearity across exposure times,
and find the clipping point by over-exposing a bright lamp. A preset belongs to the
phone it was made on.

## Licence and trademarks

The app is GPL-3.0 (`ios/LICENSE`), the Python client Apache-2.0 (`python/LICENSE`).
The name, the icon and the Senxe marks are not licensed; see `TRADEMARKS.md`.

© 2026 Senxe
