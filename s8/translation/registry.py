"""Translation provider registry with fallback chain and circuit-breaking."""

import threading
import time

from .provider import TranslationProvider
from .google import GoogleProvider
from .mymemory import MyMemoryProvider

# After this many consecutive failures a provider is skipped for this long.
_CIRCUIT_FAILURES = 3
_CIRCUIT_COOLDOWN = 120  # seconds


class TranslationRegistry:
    """Manages an ordered list of translation providers.

    On each ``translate`` call the registry tries providers in order.
    If a provider fails, the next one is attempted.  A provider that
    fails ``_CIRCUIT_FAILURES`` times in a row is skipped for
    ``_CIRCUIT_COOLDOWN`` seconds (simple circuit breaker).
    """

    def __init__(self, providers: list[TranslationProvider] | None = None) -> None:
        self._providers = providers or [GoogleProvider(), MyMemoryProvider()]
        self._lock = threading.Lock()
        self._state: dict[str, dict] = {}
        for p in self._providers:
            self._state[p.name] = {
                "failures": 0,
                "circuit_open_until": 0.0,
            }

    @property
    def providers(self) -> list[TranslationProvider]:
        return list(self._providers)

    def translate(self, text: str, src: str, tgt: str) -> str:
        """Translate *text* trying each provider in order.

        Raises ``RuntimeError`` if every provider fails.
        """
        last_error: Exception | None = None
        now = time.time()
        for provider in self._providers:
            # Skip unavailable providers (rate-limited / circuit-open).
            if not provider.is_available():
                continue
            state = self._state[provider.name]
            if now < state["circuit_open_until"]:
                continue
            try:
                result = provider.translate(text, src, tgt)
                # Success → reset failure counter.
                state["failures"] = 0
                return result
            except Exception as exc:  # noqa: BLE001
                last_error = exc
                state["failures"] += 1
                if state["failures"] >= _CIRCUIT_FAILURES:
                    state["circuit_open_until"] = time.time() + _CIRCUIT_COOLDOWN
                    state["failures"] = 0
        raise RuntimeError(f"All translation providers failed: {last_error}")


def get_registry() -> TranslationRegistry:
    """Create and return the default provider registry.

    Default chain: Google (primary) → MyMemory (fallback).
    """
    return TranslationRegistry()
