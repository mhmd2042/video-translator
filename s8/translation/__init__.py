"""Translation provider abstraction for the S8 server."""

from .provider import TranslationProvider
from .google import GoogleProvider
from .mymemory import MyMemoryProvider
from .registry import TranslationRegistry, get_registry

__all__ = [
    "TranslationProvider",
    "GoogleProvider",
    "MyMemoryProvider",
    "TranslationRegistry",
    "get_registry",
]
