"""MyMemory translation provider (free, no key needed)."""

import json
import urllib.parse
import urllib.request

from .provider import TranslationProvider

# MyMemory hard limit is 500 chars per request; stay slightly under.
_CHUNK_LIMIT = 480


class MyMemoryProvider(TranslationProvider):
    """Translate via the MyMemory API.

    Automatically splits text into chunks that respect the API character
    limit.  Newlines are used as primary split points so that segment
    alignment is preserved when the caller joins multiple subtitle lines.
    """

    name = "mymemory"

    def is_available(self) -> bool:
        return True

    def translate(self, text: str, src: str, tgt: str) -> str:
        chunks = self._split(text)
        out_parts: list[str] = []
        for ch in chunks:
            out_parts.append(self._translate_chunk(ch, src, tgt))
        return "\n".join(out_parts)

    # ------------------------------------------------------------------
    # Internal helpers
    # ------------------------------------------------------------------

    def _split(self, text: str) -> list[str]:
        """Split *text* into chunks of at most ``_CHUNK_LIMIT`` characters.

        Splits on newline boundaries first; if a single line is still too
        long it falls back to word-boundary splitting.
        """
        lines = text.split("\n")
        chunks: list[str] = []
        cur: list[str] = []
        cur_len = 0
        for ln in lines:
            if cur and cur_len + len(ln) + 1 > _CHUNK_LIMIT:
                chunks.append("\n".join(cur))
                cur, cur_len = [], 0
            cur.append(ln)
            cur_len += len(ln) + 1
        if cur:
            chunks.append("\n".join(cur))

        # Second pass: handle over-long lines by splitting on words.
        result: list[str] = []
        for ch in chunks:
            if len(ch) <= _CHUNK_LIMIT:
                result.append(ch)
            else:
                words: list[str] = []
                wlen = 0
                for w in ch.split(" "):
                    if words and wlen + len(w) + 1 > _CHUNK_LIMIT:
                        result.append(" ".join(words))
                        words, wlen = [], 0
                    words.append(w)
                    wlen += len(w) + 1
                if words:
                    result.append(" ".join(words))
        return result

    def _translate_chunk(self, text: str, src: str, tgt: str) -> str:
        url = "https://api.mymemory.translated.net/get"
        q = urllib.parse.urlencode({"q": text, "langpair": f"{src}|{tgt}"})
        req = urllib.request.Request(
            f"{url}?{q}", headers={"User-Agent": "Mozilla/5.0"}
        )
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        rd = data.get("responseData", {})
        out = (rd.get("translatedText") or "").strip()
        if not out:
            raise RuntimeError(
                f"MyMemory failed: {data.get('responseDetails', data)}"
            )
        return out
