# bursty (Python client)

Drive the Bursty iPhone app from a computer: check the lock, set exposure,
fetch raw frames, use presets. See the top-level README for the app itself.

```
pip install -e ./python
bursty-check http://<phone-address>:8080
bursty-auto-exposure http://<phone-address>:8080 --autofocus --lock-controls --json
```

```python
from bursty import iphone_frame_source, PhoneClient

grab = iphone_frame_source("http://192.168.1.23:8080")   # refuses an unlocked camera
frame = grab()                                            # 2-D uint16, raw green sums

phone = PhoneClient("http://192.168.1.23:8080")
phone.apply_preset("FITC plate")
```

Licence: Apache-2.0 (`LICENSE`).
