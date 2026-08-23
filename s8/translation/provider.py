"""Abstract base class for translation providers."""

from abc import ABC, abstractmethod


class TranslationProvider(ABC):
    """Base class for all translation providers.

    Each provider wraps a single translation backend (Google, MyMemory, etc.)
    and exposes a uniform ``translate`` interface.  The registry handles
    fallback chaining, caching and circuit-breaking on top of these.
    """

    @property
    @abstractmethod
    def name(self) -> str:
        """Short identifier for this provider (e.g. ``'google'``)."""

    @abstractmethod
    def translate(self, text: str, src: str, tgt: str) -> str:
        """Translate *text* from *src* to *tgt* language.

        Parameters
        ----------
        text:
            The text to translate.  May contain newline-separated segments.
        src:
            Source language code (``'auto'`` for automatic detection).
        tgt:
            Target language code.

        Returns
        -------
        str
            Translated text.

        Raises
        ------
        RuntimeError
            If the translation fails after all internal retries.
        """

    @abstractmethod
    def is_available(self) -> bool:
        """Return ``True`` if this provider can accept requests right now.

        Providers may temporarily report ``False`` after being rate-limited
        (circuit-open state).
        """
