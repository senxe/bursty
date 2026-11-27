"""Bursty: an old iPhone as a locked, raw-data light meter that a computer or an AI agent drives."""

from bursty.camera import (
    API_VERSION,
    IPhoneCameraError,
    IPhoneFrameInfo,
    IPhoneFrameSource,
    camera_record,
    iphone_frame_source,
    lock_problems,
)
from bursty.exposure import ControlsLockedError, PhoneClient, auto_expose

__all__ = [
    "API_VERSION",
    "ControlsLockedError",
    "IPhoneCameraError",
    "IPhoneFrameInfo",
    "IPhoneFrameSource",
    "PhoneClient",
    "auto_expose",
    "camera_record",
    "iphone_frame_source",
    "lock_problems",
]
__version__ = "0.1.0"
