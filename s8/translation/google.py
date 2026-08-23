"""Google Translate provider (free endpoint, no API key)."""

import json
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from .provider import TranslationProvider


class GoogleProvider(TranslationProvider):
    """Translate via the free Google Translate web endpoint.

    Rate-limit handling:
    * Minimum 0.5 s between consecutive requests (``_PACE``).
    * On HTTP 429 the provider is blocked for 300 s (``_BLOCK_DURATION``).
    * Up to 5 retry attempts with exponential back-off.
    """

    name = "google"
    _PACE = 0.5
    _BLOCK_DURATION = 300
    _MAX_ATTEMPTS = 5

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._last_request: float = 0.0
        self._blocked_until: float = 0.0

    # ------------------------------------------------------------------
    # TranslationProvider interface
    # ------------------------------------------------------------------

    def is_available(self) -> bool:
        return time.time() >= self._blocked_until

    def translate(self, text: str, src: str, tgt: str) -> str:
        if not self.is_available():
            raise RuntimeError("google-rate-limited")

        # Pace: enforce minimum interval between requests.
        with self._lock:
            wait = self._last_request + self._PACE - time.time()
            if wait > 0:
                time.sleep(wait)
            self._last_request = time.time()

        url = "https://translate.googleapis.com/translate_a/single"
        body = urllib.parse.urlencode(
            [("client", "gtx"), ("dt", "t"), ("sl", src), ("tl", tgt), ("q", text)]
        ).encode("utf-8")

        last_err = None
        for attempt in range(self._MAX_ATTEMPTS):
            try:
                req = urllib.request.Request(
                    url,
                    data=body,
                    headers={
                        "User-Agent": "Mozilla/5.0",
                        "Content-Type": "application/x-www-form-urlencoded",
                    },
                )
                with urllib.request.urlopen(req, timeout=30) as resp:
                    data = json.loads(resp.read().decode("utf-8"))
                out = "".join(seg[0] for seg in data[0] if seg and seg[0])
                if out and out.strip():
                    return out
            except urllib.error.HTTPError as exc:
                last_err = exc
                if exc.code == 429:
                    with self._lock:
                        self._blocked_until = time.time() + self._BLOCK_DURATION
                    time.sleep(min(30, 2 ** attempt))
                    continue
                raise
            except Exception as exc:  # noqa: BLE001
                last_err = exc

        raise RuntimeError(f"Google translate failed: {last_err}")
