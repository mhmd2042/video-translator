#!/usr/bin/env python3
"""Minimal stdlib-only API server for the video-translator app (Galaxy S8 / Termux).

Implements the endpoints the on-device (hybrid) flow needs:
  GET  /health
  GET  /languages
  GET  /jobs
  GET  /outputs/{file}
  POST /translate-batch
  POST /burn
  POST /video-ocr

No external Python dependencies. ffmpeg (with libass) is invoked via subprocess.
"""

import collections
import hmac
import ipaddress
import io
import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime
from email import policy
from email.parser import BytesParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def datetime_now():
    return datetime.now().strftime("%H:%M:%S")


LOG_BUFFER = collections.deque(maxlen=600)
SERVER_START = time.time()
STATS = {"translations": 0, "segments": 0, "burns": 0, "downloads": 0, "errors": 0, "docs": 0}
BURN_JOBS: dict = {}
BURN_LOCK = threading.RLock()  # RLock: _jobs_save() runs inside locked sections
BURN_PROCS: dict = {}

# --- SSE (Server-Sent Events) for real-time job push ---
_sse_clients: list = []
_sse_lock = threading.Lock()


def sse_broadcast(event: str, data: str):
    """Push an SSE event to all connected clients."""
    payload = f"event: {event}\ndata: {data}\n\n".encode("utf-8")
    dead = []
    with _sse_lock:
        for q in _sse_clients:
            try:
                q.put_nowait(payload)
            except Exception:
                dead.append(q)
        for q in dead:
            try:
                _sse_clients.remove(q)
            except ValueError:
                pass


def _sse_queue():
    """Register a new SSE client and return its queue."""
    import queue
    q = queue.Queue(maxsize=64)
    with _sse_lock:
        _sse_clients.append(q)
    return q


DATA_DIR = Path(os.environ.get("DATA_DIR", "./data"))
UPLOADS_DIR = DATA_DIR / "uploads"
OUTPUTS_DIR = DATA_DIR / "outputs"
RAW_EN_DIR = DATA_DIR / "raw_en"  # TEMP diagnostic: whisper raw English dump
DOC_INPUTS_DIR = DATA_DIR / "doc_inputs"
DOC_OUTPUTS_DIR = DATA_DIR / "doc_outputs"
UPLOADS_DIR.mkdir(parents=True, exist_ok=True)
OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)
RAW_EN_DIR.mkdir(parents=True, exist_ok=True)
DOC_INPUTS_DIR.mkdir(parents=True, exist_ok=True)
DOC_OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)

DOC_JOBS: dict = {}
DOC_LOCK = threading.RLock()  # RLock: see BURN_LOCK

# --- Job history persistence (Item 2) --------------------------------------
# BURN_JOBS/DOC_JOBS used to live only in RAM: an S8 restart wiped the whole
# history. They are now saved to jobs.json (atomic tmp+replace) on every
# mutation and restored in main() before serving.
JOBS_FILE = DATA_DIR / "jobs.json"
_JOBS_SAVE_LOCK = threading.Lock()
_jobs_last_save = 0.0
_JOBS_KEEP = 200  # newest jobs kept per kind


def _jobs_sanitize(job: dict) -> dict:
    """Copy a job keeping only JSON-safe values. Manga 'pages' holds raw
    image bytes (list of tuples) and is dropped: it cannot resume after a
    restart, and the finished zip stays on disk under output_name."""
    out = {}
    for k, v in job.items():
        if isinstance(v, (str, int, float, bool)) or v is None:
            out[k] = v
        elif isinstance(v, list) and all(
            isinstance(x, (str, int, float, bool)) or x is None for x in v
        ):
            out[k] = list(v)
        elif isinstance(v, dict):
            try:
                json.dumps(v)
                out[k] = v
            except (TypeError, ValueError):
                pass
        # anything else (bytes, tuples, ...) is dropped
    return out


def _jobs_save(force: bool = False) -> None:
    """Persist both job dicts. Debounced to at most once per 2 s unless
    force=True (terminal states: done/failed/canceled/deleted)."""
    global _jobs_last_save
    now = time.time()
    if not force and now - _jobs_last_save < 2.0:
        return
    with _JOBS_SAVE_LOCK:
        _jobs_last_save = time.time()
        try:
            with BURN_LOCK:
                burns = {jid: _jobs_sanitize(j) for jid, j in BURN_JOBS.items()}
            with DOC_LOCK:
                docs = {jid: _jobs_sanitize(j) for jid, j in DOC_JOBS.items()}
            for d in (burns, docs):
                if len(d) > _JOBS_KEEP:
                    keep = sorted(d.items(), key=lambda kv: kv[1].get("created_at", ""))[-_JOBS_KEEP:]
                    d.clear()
                    d.update(keep)
            tmp = JOBS_FILE.with_suffix(".json.tmp")
            tmp.write_text(
                json.dumps({"burn": burns, "doc": docs}, ensure_ascii=False),
                encoding="utf-8",
            )
            os.replace(tmp, JOBS_FILE)
        except Exception as e:  # noqa: BLE001
            LOG_BUFFER.append(f"{datetime_now()} jobs save failed: {e}")


def _jobs_load() -> None:
    """Restore job history at startup. Jobs interrupted by the restart
    (burning/working/queued) are marked failed: the ffmpeg/doc worker is
    gone and cannot resume, but the record + finished outputs stay."""
    if not JOBS_FILE.exists():
        return
    try:
        data = json.loads(JOBS_FILE.read_text(encoding="utf-8"))
    except Exception as e:  # noqa: BLE001
        LOG_BUFFER.append(f"{datetime_now()} jobs load failed: {e}")
        return
    for jid, job in (data.get("burn") or {}).items():
        if job.get("status") == "burning":
            job["status"] = "failed"
            job["error"] = "أُعيد تشغيل الخادم أثناء الحرق — أعد إرسال الفيديو"
            job["stage_message"] = "توقف بسبب إعادة تشغيل الخادم"
            job["finished_at"] = datetime.now().isoformat()
        BURN_JOBS[jid] = job
    for jid, job in (data.get("doc") or {}).items():
        if job.get("status") in ("working", "queued"):
            job["status"] = "failed"
            job["error"] = "أُعيد تشغيل الخادم أثناء المعالجة — أعد إرسال الملف"
            job["stage_message"] = "توقف بسبب إعادة تشغيل الخادم"
            job["finished_at"] = datetime.now().isoformat()
        DOC_JOBS[jid] = job
    LOG_BUFFER.append(
        f"{datetime_now()} jobs restored: {len(BURN_JOBS)} burn + {len(DOC_JOBS)} doc"
    )


# --- Auto-cleanup: remove old uploads/outputs and trim cache every hour ---
_MAX_FILE_AGE_S = 86400  # 24 hours
_MAX_CACHE_ENTRIES = 2000

# --- Upload size limits (C5) -------------------------------------------------
# Oversized request bodies are rejected early in do_POST (413). Videos are
# capped at 500 MB, JSON/text bodies at 10 MB. The S8 phone has ~3.7 GB
# RAM, so reading a multi-GB upload fully into memory would OOM it.
MAX_VIDEO_UPLOAD_BYTES = 500 * 1024 * 1024
MAX_TEXT_BODY_BYTES = 10 * 1024 * 1024

# --- raw_en diagnostic dumps (H11) -------------------------------------------
# OFF by default. Set RAW_EN_DUMP=1 in the environment to re-enable saving
# raw pre-translation segments under data/raw_en/ (privacy-sensitive:
# full video transcripts are kept on disk). The directory is also swept
# by the periodic cleanup pass.
RAW_EN_ENABLED = os.environ.get("RAW_EN_DUMP", "0") == "1"


def _cleanup_job_files(job_id: str):
    """Remove all files associated with a job_id from uploads/ and outputs/."""
    for d in (UPLOADS_DIR, OUTPUTS_DIR):
        if not d.exists():
            continue
        for f in d.iterdir():
            if f.is_file() and (f.name == f"{job_id}.mp4"
                                or f.name.startswith(f"{job_id}_")
                                or f.name.startswith(f"{job_id}.")):
                try:
                    f.unlink(missing_ok=True)
                except OSError:
                    pass

def _cleanup_old_files():
    """Delete uploaded/output files older than _MAX_FILE_AGE_S and trim cache."""
    while True:
        time.sleep(3600)  # run every hour
        _do_cleanup_pass()


def _do_cleanup_pass():
    """Single cleanup pass: remove old files and trim cache."""
    now = time.time()
    for d in (UPLOADS_DIR, OUTPUTS_DIR, DOC_INPUTS_DIR, DOC_OUTPUTS_DIR, RAW_EN_DIR):
        if not d.exists():
            continue
        for f in d.iterdir():
            if f.is_file() and (now - f.stat().st_mtime) > _MAX_FILE_AGE_S:
                try:
                    f.unlink()
                except OSError:
                    pass
    # Trim translate cache if too large
    with _translate_lock:
        if len(_translate_cache) > _MAX_CACHE_ENTRIES:
            keys = list(_translate_cache.keys())
            for k in keys[: len(keys) // 2]:
                _translate_cache.pop(k, None)

threading.Thread(target=_cleanup_old_files, daemon=True).start()

# client-facing token bucket for translation requests (capacity 40, refill 8/s)
_TOKEN_BUCKET = {"tokens": 40.0, "last": time.time()}


def _acquire_translate_token() -> bool:
    with _translate_lock:
        now = time.time()
        _TOKEN_BUCKET["tokens"] = min(
            40.0, _TOKEN_BUCKET["tokens"] + (now - _TOKEN_BUCKET["last"]) * 8.0
        )
        _TOKEN_BUCKET["last"] = now
        if _TOKEN_BUCKET["tokens"] >= 1.0:
            _TOKEN_BUCKET["tokens"] -= 1.0
            return True
        return False

FFMPEG = os.environ.get("FFMPEG_PATH", "ffmpeg")
PORT = int(os.environ.get("PORT", "8001"))
FONTS_DIR = os.environ.get("FONTS_DIR", "/data/data/com.termux/files/usr/share/fonts/TTF")
# No token is embedded in source. The secret comes ONLY from a token.txt
# file next to this script, or (fallback) the AUTH_TOKEN env var. If neither
# is set the server fails CLOSED: every protected request returns 401.
AUTH_BASE_TOKEN = os.environ.get("AUTH_TOKEN", "")


def _resolve_auth_token() -> str:
    """Effective auth token: token.txt (same directory) overrides the env
    value. This lets the operator rotate the secret by dropping in a file —
    no code change, nothing compiled, nothing logged."""
    token = AUTH_BASE_TOKEN
    try:
        token_file = Path(__file__).parent / "token.txt"
        if token_file.exists():
            disk_token = token_file.read_text().strip()
            if disk_token:
                token = disk_token
    except OSError:
        pass
    return token


AUTH_TOKEN = _resolve_auth_token()


def _const_eq(a: str, b: str) -> bool:
    """Constant-time string comparison (timing-safe match)."""
    try:
        return hmac.compare_digest(a.encode("utf-8"), b.encode("utf-8"))
    except Exception:
        return False


# Brute-force sentinel: recent auth failures, sliding window, tracked
# PER CLIENT IP. The old code used one GLOBAL deque: a single client
# polling a protected endpoint without a valid token (e.g. the app's SSE
# reconnect loop after a 401) could trip the window for everybody, and
# every later request -- including a legitimate POST /translate-batch --
# then came back 429 ("too many attempts") until some client happened
# to authenticate successfully. Per-IP tracking keeps one bad client
# from poisoning the whole server; a global backstop (much higher)
# still blunts a distributed brute-force flood. Stale entries are
# pruned on every check, so the throttle self-heals after the window
# passes even with no successful login.
# (Quick Tunnels present every remote caller as 127.0.0.1; on the LAN
# deployment the clients have distinct addresses, which is what this
# per-IP window relies on.)
_AUTH_FAILURES = {}  # client ip -> deque of failure timestamps (monotonic)
_AUTH_GLOBAL_FAILURES = collections.deque()  # all failures, backstop
_AUTH_MAX_FAILURES = 15
_AUTH_GLOBAL_MAX_FAILURES = 120
_AUTH_FULL_WINDOW = 30.0  # seconds


def _prune_failures(dq) -> None:
    now = time.monotonic()
    while dq and now - dq[0] > _AUTH_FULL_WINDOW:
        dq.popleft()


def _auth_failure_throttled(ip: str) -> bool:
    """Record an auth failure from `ip`; True once that client (or the
    whole server) exceeds the limit inside the window (caller then
    replies 429 with Retry-After)."""
    _prune_failures(_AUTH_GLOBAL_FAILURES)
    dq = _AUTH_FAILURES.setdefault(ip, collections.deque())
    _prune_failures(dq)
    now = time.monotonic()
    dq.append(now)
    _AUTH_GLOBAL_FAILURES.append(now)
    return len(dq) > _AUTH_MAX_FAILURES or len(_AUTH_GLOBAL_FAILURES) > _AUTH_GLOBAL_MAX_FAILURES


def _auth_over_limit(ip: str) -> bool:
    _prune_failures(_AUTH_GLOBAL_FAILURES)
    dq = _AUTH_FAILURES.get(ip)
    if dq is not None:
        _prune_failures(dq)
        if len(dq) > _AUTH_MAX_FAILURES:
            return True
    return len(_AUTH_GLOBAL_FAILURES) > _AUTH_GLOBAL_MAX_FAILURES


def _auth_failure_reset(ip: str) -> None:
    _AUTH_FAILURES.pop(ip, None)


def _safe_name(name: str) -> str:
    """Sanitize an uploaded filename: strip path, CR/LF and control chars."""
    base = os.path.basename((name or "").replace("\\", "/"))
    base = "".join(ch for ch in base if ch >= " " and ch != "\x7f")
    return base or "file"

SUBTITLE_STYLE = (
    "FontName={font},FontSize=24,PrimaryColour=&H00FFFFFF,"
    "SecondaryColour=&H000000FF,OutlineColour=&H80000000,BackColour=&H80000000,"
    "Bold=1,Italic=0,BorderStyle=1,Outline=2,Shadow=1,Alignment=2,MarginV=30"
)

RTL_LANGUAGES = {"ar", "fa", "ur", "he", "ps", "sd", "ug"}

LANGUAGES = {
    "ar": "العربية", "en": "English", "fr": "Français", "es": "Español",
    "de": "Deutsch", "pt": "Português", "ru": "Русский", "tr": "Türkçe",
    "it": "Italiano", "nl": "Nederlands", "ja": "日本語", "ko": "한국어",
    "zh": "中文", "hi": "हिन्दी", "ur": "اردو", "fa": "فارسی",
    "id": "Bahasa Indonesia", "vi": "Tiếng Việt", "th": "ไทย", "pl": "Polski",
    "uk": "Українська", "he": "עברית", "el": "Ελληνικά", "sv": "Svenska",
    "da": "Dansk", "no": "Norsk", "fi": "Suomi", "cs": "Čeština",
    "ro": "Română", "hu": "Magyar", "bg": "Български", "az": "Azərbaycanca",
    "kk": "Қазақша", "ta": "தமிழ்", "bn": "বাংলা", "ms": "Bahasa Melayu",
    "tl": "Filipino", "is": "Íslenska", "sq": "Shqip", "lv": "Latviešu",
    "lt": "Lietuvių", "et": "Eesti", "ka": "ქართული", "be": "Беларуская",
    "sr": "Српски", "sk": "Slovenčina", "hr": "Hrvatski", "sl": "Slovenščina",
    "hy": "Հայերեն", "mk": "Македонски", "mn": "Монгол",
}


def _subtitle_style(target_lang: str, style: dict | None = None) -> str:
    """ASS force_style for the ffmpeg `subtitles` filter.

    Without [style] this returns the historical per-language default
    (Noto Naskh Arabic for RTL targets, DejaVu Sans otherwise, size 24,
    white, bottom-centre). With [style] — the JSON object the app sends
    as the `subtitle_style` burn field (fontSize / colorHex / outline /
    shadow / background / position / bold) — the matching fields are
    overridden. Every value is validated/clamped here: a bad client value
    can never reach the ffmpeg command line (the font name itself is
    never client-controlled).
    """
    font = "Noto Naskh Arabic" if target_lang in RTL_LANGUAGES else "DejaVu Sans"
    if not isinstance(style, dict):
        return SUBTITLE_STYLE.format(font=font)
    try:
        size = int(style.get("fontSize", 24))
    except (TypeError, ValueError):
        size = 24
    size = max(16, min(48, size))
    color = str(style.get("colorHex", "FFFFFF")).lstrip("#").upper()
    if not re.fullmatch(r"[0-9A-F]{6}", color):
        color = "FFFFFF"
    # ASS colours are &HAABBGGRR; primary is opaque (alpha 00).
    primary = "&H00" + color[4:6] + color[2:4] + color[0:2]
    try:
        outline = int(style.get("outline", 2))
    except (TypeError, ValueError):
        outline = 2
    outline = max(0, min(4, outline))
    try:
        shadow = int(style.get("shadow", 1))
    except (TypeError, ValueError):
        shadow = 1
    shadow = max(0, min(2, shadow))
    background = str(style.get("background", "none"))
    border_style = {"box": 3, "semi": 4}.get(background, 1)
    back = "&H00000000" if background == "box" else "&H80000000"
    alignment = 8 if str(style.get("position", "bottom")) == "top" else 2
    bold = 1 if style.get("bold", True) else 0
    return (
        f"FontName={font},FontSize={size},PrimaryColour={primary},"
        "SecondaryColour=&H000000FF,OutlineColour=&H80000000,"
        f"BackColour={back},Bold={bold},Italic=0,"
        f"BorderStyle={border_style},Outline={outline},Shadow={shadow},"
        f"Alignment={alignment},MarginV=30"
    )


# ---------------------------------------------------------------------------
# Translation (Google Translate free endpoint, no API key)
# ---------------------------------------------------------------------------

_translate_cache: dict = {}
_translate_lock = threading.Lock()

# Run one cleanup pass at startup to remove orphan files from previous runs
_do_cleanup_pass()
_TRANSLATE_CHUNK = 1400  # max chars per joined batch request
_google_last = 0.0
_GOOGLE_PACE = 0.5  # min seconds between Google requests (avoid 429 bursts)
_google_blocked_until = 0.0  # skip Google until this time when 429 is seen
_deepl_last = 0.0


def _google_blocked() -> bool:
    return time.time() < _google_blocked_until


def _translate_raw(text: str, src: str, tgt: str) -> str:
    """Translate one block of text (may contain newline-separated segments)."""
    global _google_last, _google_blocked_until
    if _google_blocked():
        raise RuntimeError("google-rate-limited")
    with _translate_lock:
        wait = _google_last + _GOOGLE_PACE - time.time()
        if wait > 0:
            time.sleep(wait)
        _google_last = time.time()
    url = "https://translate.googleapis.com/translate_a/single"
    body = urllib.parse.urlencode(
        [("client", "gtx"), ("dt", "t"), ("sl", src), ("tl", tgt), ("q", text)]
    ).encode("utf-8")
    last_err = None
    for attempt in range(5):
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
        except urllib.error.HTTPError as e:
            last_err = e
            if e.code == 429:
                _google_blocked_until = time.time() + 300  # re-check Google in 5 min
                sleep = min(30, 2 ** attempt)
                time.sleep(sleep)
                continue
            raise
        except Exception as e:  # noqa: BLE001
            last_err = e
    raise RuntimeError(f"الترجمة فشلت: {last_err}")


_MYMEMORY_MAX = 480  # MyMemory hard limit is 500 chars per request


def _translate_mymemory(text: str, src: str, tgt: str) -> str:
    url = "https://api.mymemory.translated.net/get"
    q = urllib.parse.urlencode({"q": text, "langpair": f"{src}|{tgt}"})
    req = urllib.request.Request(f"{url}?{q}", headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    rd = data.get("responseData", {})
    out = (rd.get("translatedText") or "").strip()
    if not out:
        raise RuntimeError(f"MyMemory فشل: {data.get('responseDetails', data)}")
    return out


def _translate_fallback(text: str, src: str, tgt: str) -> str:
    """MyMemory fallback for joined multi-segment text. Splits into <=480-char
    chunks on newline boundaries so segment alignment is preserved."""
    lines = text.split("\n")
    chunks, cur, cur_len = [], [], 0
    for ln in lines:
        if cur and cur_len + len(ln) + 1 > _MYMEMORY_MAX:
            chunks.append("\n".join(cur))
            cur, cur_len = [], 0
        cur.append(ln)
        cur_len += len(ln) + 1
    if cur:
        chunks.append("\n".join(cur))
    out_parts = []
    for ch in chunks:
        if len(ch) <= _MYMEMORY_MAX:
            out_parts.append(_translate_mymemory(ch, src, tgt))
        else:
            # single over-long line: split on words, translate, join with space
            words, wcur, wlen = [], [], 0
            for w in ch.split(" "):
                if wcur and wlen + len(w) + 1 > _MYMEMORY_MAX:
                    out_parts.append(_translate_mymemory(" ".join(wcur), src, tgt))
                    wcur, wlen = [], 0
                wcur.append(w)
                wlen += len(w) + 1
            if wcur:
                out_parts.append(_translate_mymemory(" ".join(wcur), src, tgt))
    return "\n".join(out_parts)


# ---------------------------------------------------------------------------
# Phone relay: translation requests are forwarded to the Android app, which
# calls Google Translate over its own network (e.g. mobile LTE). This keeps
# working when the server's public IP is rate-limited/blocked by providers.
# ---------------------------------------------------------------------------

_relay_hosts: list = []
_relay_port = 8899
_relay_lock = threading.Lock()
_relay_last_error: str = ""
_relay_fails = 0
_relay_open_until = 0.0


def _my_lan_ip() -> str:
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
        finally:
            s.close()
    except Exception:  # noqa: BLE001
        return "127.0.0.1"


_MY_LAN_NET = None
try:
    _MY_LAN_NET = ipaddress.ip_network(f"{_my_lan_ip()}/24", strict=False)
except Exception:  # noqa: BLE001
    pass


def _relay_set(hosts: list, port: int) -> None:
    """Register relay phones. Only same-LAN private addresses are kept so
    remote clients registering as relays can't slow translations down."""
    global _relay_hosts, _relay_port
    with _relay_lock:
        _relay_hosts = []
        for h in (hosts or []):
            if not isinstance(h, str) or not h.strip():
                continue
            try:
                hip = ipaddress.ip_address(h.strip())
                if _MY_LAN_NET and hip in _MY_LAN_NET:
                    _relay_hosts.append(h.strip())
            except ValueError:
                continue
        _relay_port = int(port or 8899)


def _relay_hosts_snapshot():
    with _relay_lock:
        return list(_relay_hosts), _relay_port


def _translate_relay(text: str, src: str, tgt: str) -> str:
    """Forward one translation block to the phone relay (Google over LTE).
    Circuit breaker: after 3 consecutive failures the relay is skipped for
    120s so the server goes straight to its own direct Google."""
    global _relay_last_error, _relay_fails, _relay_open_until
    if time.time() < _relay_open_until:
        raise RuntimeError("relay-circuit-open")
    hosts, port = _relay_hosts_snapshot()
    if not hosts:
        raise RuntimeError("no-relay-registered")
    last = None
    body = json.dumps({"src": src, "tgt": tgt, "text": text}).encode("utf-8")
    for host in hosts:
        url = f"http://{host}:{port}/translate"
        try:
            req = urllib.request.Request(
                url, data=body,
                headers={"Content-Type": "application/json", "User-Agent": "s8-server"},
            )
            with urllib.request.urlopen(req, timeout=15) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            out = (data.get("text") or "").strip()
            if out:
                _relay_last_error = ""
                _relay_fails = 0
                return out
            last = RuntimeError(f"relay empty reply from {host}")
        except Exception as e:  # noqa: BLE001
            last = e
            _relay_last_error = f"{host}:{e}"
    _relay_fails += 1
    if _relay_fails >= 3:
        _relay_open_until = time.time() + 120
        _relay_fails = 0
        _relay_last_error = "relay circuit open (skip 120s)"
    raise RuntimeError(f"relay failed: {last}")


def _translate_bing(text: str, src: str, tgt: str) -> str:
    """Translate via deep-translator Microsoft Translator (free, no API key needed)."""
    try:
        from deep_translator import MicrosoftTranslator
        if src == "auto":
            src = "auto"
        tr = MicrosoftTranslator(source=src, target=tgt)
        out = tr.translate(text)
        if out and out.strip():
            return out.strip()
    except Exception as e:  # noqa: BLE001
        raise RuntimeError(f"Bing translate failed: {e}") from e
    raise RuntimeError("Bing translate returned empty")


def _translate_all(text: str, src: str, tgt: str) -> str:
    """Chain: DeepL API (if key set, works from blocked IPs) -> phone relay
    -> direct Google -> Bing (via deep-translator) -> MyMemory."""
    if _deepl_api_key():
        try:
            return _translate_deepl(text, src, tgt)
        except Exception as e:  # noqa: BLE001
            LOG_BUFFER.append(f"{datetime_now()} translate deepl failed: {str(e)[:120]}")
    try:
        return _translate_relay(text, src, tgt)
    except Exception as e:  # noqa: BLE001
        LOG_BUFFER.append(f"{datetime_now()} translate relay failed: {str(e)[:120]}")
    try:
        return _translate_raw(text, src, tgt)
    except Exception as e:  # noqa: BLE001
        LOG_BUFFER.append(f"{datetime_now()} translate google failed: {str(e)[:120]}")
    try:
        return _translate_bing(text, src, tgt)
    except Exception as e:  # noqa: BLE001
        LOG_BUFFER.append(f"{datetime_now()} translate bing failed: {str(e)[:120]}")
    return _translate_fallback(text, src, tgt)


# ---------------------------------------------------------------------------
# DeepL API Developer free tier: 1,000,000 chars TOTAL (non-renewing).
# Free keys end in ":fx" and use api-free.deepl.com; paid keys (no ":fx")
# use api.deepl.com. Key: env DEEPL_API_KEY or a file "<DATA_DIR>/deepl.key"
# (one line), or POST /set-deepl-key. See GET /deepl-usage for quota left.
# ---------------------------------------------------------------------------

_deepl_key: str = os.environ.get("DEEPL_API_KEY", "").strip()
_deepl_key_lock = threading.Lock()


def _deepl_key_file() -> Path:
    return DATA_DIR / "deepl.key"


def _deepl_api_key() -> str:
    global _deepl_key
    if not _deepl_key:
        try:
            _deepl_key = _deepl_key_file().read_text(encoding="utf-8").strip()
        except OSError:
            pass
    return _deepl_key


def _deepl_set_key(key: str) -> None:
    global _deepl_key
    with _deepl_key_lock:
        _deepl_key = (key or "").strip()
        try:
            _deepl_key_file().write_text(_deepl_key, encoding="utf-8")
        except OSError as e:
            LOG_BUFFER.append(f"{datetime_now()} deepl key save failed: {e}")


_DEEPL_PACE = 1.2  # API Free is strict about rate limits


def _deepl_host(key: str) -> str:
    # Free keys end in ":fx" -> api-free.deepl.com; paid keys -> api.deepl.com.
    # (Paid tier is not used yet; this only keeps the host correct.)
    return "api-free.deepl.com" if key.endswith(":fx") else "api.deepl.com"


def _translate_deepl(text: str, src: str, tgt: str) -> str:
    global _deepl_last
    key = _deepl_api_key()
    with _translate_lock:
        wait = _deepl_last + _DEEPL_PACE - time.time()
        if wait > 0:
            time.sleep(wait)
        _deepl_last = time.time()
    # Never force auto -> 'en': a non-English video would be translated as
    # if it were English. DeepL auto-detects when source_lang is omitted.
    form_dict = {"auth_key": key, "text": text, "target_lang": tgt}
    if src != "auto":
        form_dict["source_lang"] = src
    form = urllib.parse.urlencode(form_dict).encode("utf-8")
    req = urllib.request.Request(
        f"https://{_deepl_host(key)}/v2/translate",
        data=form,
        headers={"Content-Type": "application/x-www-form-urlencoded", "User-Agent": "Mozilla/5.0"},
    )
    with urllib.request.urlopen(req, timeout=40) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    trs = data.get("translations") or []
    if not trs:
        raise RuntimeError(f"DeepL فشل: {data}")
    return (trs[0].get("text") or "").strip()


def _deepl_usage() -> dict:
    """GET /v2/usage from the right DeepL host.

    Returns DeepL's usage object (character_count / character_limit).
    Free tier: 1,000,000 chars total, non-renewing. Raises if no key
    is set or DeepL rejects the request.
    """
    key = _deepl_api_key()
    if not key:
        raise RuntimeError("DeepL key not set")
    req = urllib.request.Request(
        f"https://{_deepl_host(key)}/v2/usage",
        headers={"Authorization": f"DeepL-Auth-Key {key}", "User-Agent": "Mozilla/5.0"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def _has_translatable_chars(text: str) -> bool:
    return bool(text.strip()) and bool(re.search(r"[^\W\d_]", text, re.UNICODE))


# English slang/contraction expansion + de-censoring, applied BEFORE
# translation so Google Translate sees the intended meaning (American movies
# often use fast, contracted, informal and profane speech).
_EN_SLANG = {
    "gonna": "going to", "wanna": "want to", "gotta": "have to",
    "gimme": "give me", "lemme": "let me", "dunno": "do not know",
    "kinda": "kind of", "sorta": "sort of", "oughta": "ought to",
    "outta": "out of", "whatcha": "what do you", "gotcha": "got you",
    "betcha": "bet you", "y'know": "you know", "c'mon": "come on",
    "aight": "alright", "y'all": "you all", "'cause": "because",
    "'em": "them", "ain't": "is not", "cuz": "because",
    "howdy": "hello",
}
_EN_SLANG_RE = re.compile(
    r"(?<!\w)(" + "|".join(re.escape(w) for w in sorted(_EN_SLANG, key=len, reverse=True)) + r")(?!\w)",
    re.IGNORECASE,
)
_EN_CENSORED = {
    "f**k": "fuck", "f*ck": "fuck", "s**t": "shit", "sh*t": "shit",
    "b**ch": "bitch", "b*tch": "bitch", "a**": "ass", "a*s*s": "ass",
    "d*mn": "damn", "h*ll": "hell", "d*ck": "dick", "p*ssy": "pussy",
    "c*nt": "cunt", "n*gga": "nigga", "n*gger": "nigger",
}
_EN_CENSORED_RE = re.compile(
    r"(?<!\w)(" + "|".join(re.escape(w) for w in sorted(_EN_CENSORED, key=len, reverse=True)) + r")(?!\w)",
    re.IGNORECASE,
)


def _looks_like_english(text: str) -> bool:
    ascii_letters = sum(1 for c in text if c.isascii() and c.isalpha())
    total = sum(1 for c in text if c.isalpha())
    return total > 0 and ascii_letters / total >= 0.85


def normalize_english(text: str) -> str:
    text = _EN_SLANG_RE.sub(lambda m: _EN_SLANG[m.group(1).lower()], text)
    text = _EN_CENSORED_RE.sub(lambda m: _EN_CENSORED[m.group(1).lower()], text)
    return text


_SENTENCE_END = (".", "!", "?", "\u3002", "\uff01", "\uff1f", "\u2026")


def _detect_source_lang(text: str) -> str:
    """Best-effort source language from script (for src='auto').

    Providers behave badly with a blind 'auto': DeepL used to be forced to
    'en', and Bing's auto-detect is weak on short fragments. Returns 'auto'
    when nothing conclusive is found so Google can still auto-detect.
    """
    hiragana = any("\u3040" <= c <= "\u30ff" or "\u31f0" <= c <= "\u31ff" for c in text)
    if hiragana:
        return "ja"
    if any("\uac00" <= c <= "\ud7af" for c in text):
        return "ko"
    cjk = sum(1 for c in text if "\u4e00" <= c <= "\u9fff" or "\u3400" <= c <= "\u4dbf")
    arabic = sum(1 for c in text if "\u0600" <= c <= "\u06ff")
    cyrillic = sum(1 for c in text if "\u0400" <= c <= "\u04ff")
    latin = sum(1 for c in text if c.isascii() and c.isalpha())
    if cjk and cjk >= latin:
        return "zh"
    if arabic and arabic >= latin:
        return "ar"
    if cyrillic and cyrillic >= latin:
        return "ru"
    if latin and _looks_like_english(text):
        return "en"
    return "auto"


def _group_into_sentences(pending: list) -> list:
    """Group adjacent segments into sentence-sized groups.

    Whisper segments often split mid-sentence; translating each fragment in
    isolation loses context. Groups accumulate segments until the text ends
    with sentence-final punctuation (and is long enough to be worth it) or
    grows past ~500 chars, so a batch cut rarely lands mid-sentence.
    """
    groups: list = []
    cur: list = []
    cur_len = 0
    for pair in pending:
        cur.append(pair)
        cur_len += len(pair[1]) + 1
        text = pair[1].strip()
        ends_sentence = text.endswith(_SENTENCE_END)
        if (ends_sentence and cur_len >= 80) or cur_len > 500:
            groups.append(cur)
            cur, cur_len = [], 0
    if cur:
        groups.append(cur)
    return groups


def translate_segments(segments: list, src: str, tgt: str, on_progress=None) -> dict:
    """Translate many segments with context: adjacent segments are joined with
    newlines so the provider sees a full paragraph, not isolated fragments.
    Returns {id: translated_text}."""
    # Resolve 'auto' once from the whole transcript instead of per-segment
    # guessing, so every provider in the chain gets the real source language.
    resolved_src = src
    if src == "auto":
        joined_all = " ".join(str(it.get("text") or "") for it in segments)
        resolved_src = _detect_source_lang(joined_all)
    is_en = resolved_src == "en"
    results: dict = {}
    pending: list = []
    for item in segments:
        iid = item.get("id")
        text = str(item.get("text") or "").strip()
        if is_en:
            text = normalize_english(text)
        if not _has_translatable_chars(text) or src == tgt:
            results[iid] = text
            continue
        pending.append((iid, text))

    # Sentence-aware batches: group first, then pack groups (never splitting
    # a group) up to the chunk limit.
    batches: list = []
    cur: list = []
    cur_len = 0
    for group in _group_into_sentences(pending):
        glen = sum(len(t) + 1 for _, t in group)
        if cur and cur_len + glen > _TRANSLATE_CHUNK:
            batches.append(cur)
            cur, cur_len = [], 0
        cur.extend(group)
        cur_len += glen
    if cur:
        batches.append(cur)

    total = len(batches)
    for batch_index, batch in enumerate(batches):
        joined = "\n".join(t for _, t in batch)
        cache_key = f"{resolved_src}|{tgt}|{joined}"
        with _translate_lock:
            cached = _translate_cache.get(cache_key)
        if cached is not None:
            translated = cached
        else:
            translated = _translate_all(joined, resolved_src, tgt)
            if translated.strip():
                with _translate_lock:
                    _translate_cache[cache_key] = translated

        parts = translated.split("\n")
        if len(parts) == len(batch) + 1 and not parts[-1].strip():
            parts = parts[:-1]
        if len(parts) == len(batch):
            for (iid, _orig), tr in zip(batch, parts):
                results[iid] = tr.strip()
        else:
            for iid, text in batch:
                key = f"{resolved_src}|{tgt}|{text}"
                with _translate_lock:
                    cached = _translate_cache.get(key)
                if cached is not None:
                    results[iid] = cached
                    continue
                tr = _translate_all(text, resolved_src, tgt)
                if tr.strip():
                    with _translate_lock:
                        _translate_cache[key] = tr
                results[iid] = tr.strip()

        # Empty-result guard: a provider can return an empty line for a segment
        # (alignment path) or a transient glitch can produce an empty result for
        # a genuinely translatable segment. Never hand back 200 with an empty
        # translation silently: retry that segment once (uncached) and if it is
        # still empty, fail loudly so the client gets a clear error (502) and
        # the caller sees the segment id in the log.
        for iid, text in batch:
            if not results.get(iid, "").strip():
                tr = _translate_all(text, resolved_src, tgt)
                if tr and tr.strip():
                    results[iid] = tr.strip()
                    continue
                raise RuntimeError(
                    f"empty translation for segment {iid!r} "
                    f"(src={resolved_src}, tgt={tgt}, text={text[:80]!r})"
                )
        if on_progress and total:
            on_progress(int((batch_index + 1) * 100 / total))
    return results


# ---------------------------------------------------------------------------
# Video OCR (Item 6): read burned-in on-screen text with the Termux
# Tesseract (already installed; same prep + tessdata resolution as
# doc_translator._ocr_words). One frame every `interval_sec` seconds;
# consecutive frames with identical text merge into one timed segment.
# Runs synchronously: on the S8 a frame costs ~1-4 s of CPU, so the
# caller caps frames (default 120) and uses a long timeout.
# ---------------------------------------------------------------------------

def _ocr_normalize(text: str) -> str:
    return re.sub(r"\s+", " ", text or "").strip()


def _ocr_merge(frames, interval_ms: int) -> list:
    """frames: [(start_ms, raw_text)] in time order -> timed segments.

    Consecutive frames with the same usable text merge into one segment;
    a different/empty frame closes the open one. Text shorter than 3
    chars or without any letter is ignored (noise / page numbers).
    """
    segs: list = []
    cur = None
    for start_ms, raw in frames:
        text = _ocr_normalize(raw)
        usable = len(text) >= 3 and bool(re.search(r"[^\W\d_]", text, re.UNICODE))
        if usable and cur is not None and cur["text"] == text:
            cur["end_ms"] = start_ms + interval_ms
            continue
        if cur is not None:
            segs.append(cur)
            cur = None
        if usable:
            cur = {"start_ms": start_ms, "end_ms": start_ms + interval_ms, "text": text}
    if cur is not None:
        segs.append(cur)
    return segs


def _ocr_frame_text(image_path: Path, langs: str) -> str:
    """OCR one frame (plain text, psm 6 = uniform block of text)."""
    from doc_translator import TESS_BIN, _tessdata_dir_for
    from PIL import Image, ImageFilter, ImageOps

    parts = [q for q in langs.split("+") if q.strip()]
    if not parts:
        raise RuntimeError("no OCR languages given")
    dirs = {}
    system_langs = None
    for q in parts:
        d = _tessdata_dir_for(q)
        if d is None:
            # Not in the Termux tessdata dirs: ask the system tesseract
            # (a normal Linux install, e.g. the dev laptop) whether it
            # has the language; "" means "use tesseract's built-in default".
            if system_langs is None:
                try:
                    out = subprocess.run(
                        [TESS_BIN, "--list-langs"],
                        capture_output=True, text=True, timeout=30,
                    )
                    system_langs = set(out.stdout.split())
                except Exception:  # noqa: BLE001
                    system_langs = set()
            if q not in system_langs:
                raise RuntimeError(f"OCR language data missing on server: '{q}'")
            dirs.setdefault("", []).append(q)
        else:
            dirs.setdefault(str(d), []).append(q)
    if len(dirs) > 1:
        raise RuntimeError("OCR languages must share one tessdata dir: " + langs)
    tess_dir = next(iter(dirs))
    prep = Image.open(image_path).convert("L")
    w, h = prep.size
    if w * h > 800_000:
        scale = (800_000 / (w * h)) ** 0.5
        prep = prep.resize((int(w * scale), int(h * scale)), Image.LANCZOS)
    prep = ImageOps.autocontrast(prep, cutoff=2)
    prep = prep.filter(ImageFilter.SHARPEN).convert("RGB")
    with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tmp:
        tmp_name = tmp.name
    prep.save(tmp_name)
    try:
        env = dict(os.environ)
        if tess_dir:
            env["TESSDATA_PREFIX"] = tess_dir
        cmd = [TESS_BIN, tmp_name, "stdout", "-l", "+".join(parts), "--psm", "6"]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120, env=env)
        if proc.returncode != 0:
            raise RuntimeError(f"tesseract failed: {(proc.stderr or '').strip()[:200]}")
        return proc.stdout or ""
    finally:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass


# ---------------------------------------------------------------------------
# ffmpeg burn
# ---------------------------------------------------------------------------

def burn_srt(video_path: Path, srt_text: str, target_lang: str, output_path: Path, job_id: str | None = None, style: dict | None = None) -> Path:
    srt_path = UPLOADS_DIR / f"{output_path.stem}.srt"
    srt_path.write_text(srt_text, encoding="utf-8")

    video_abs = str(video_path.resolve())
    srt_abs = str(srt_path.resolve())
    srt_for_filter = srt_abs.replace("\\", "/").replace(":", "\\:")
    escaped = srt_for_filter.replace("'", "\\'")
    fontsdir = f":fontsdir={FONTS_DIR}" if os.path.isdir(FONTS_DIR) else ""
    vf = f"subtitles='{escaped}'{fontsdir}:force_style='{_subtitle_style(target_lang, style)}'"

    cmd = [
        FFMPEG, "-y", "-i", video_abs,
        "-vf", vf,
        "-map", "0:v:0", "-map", "0:a:0?",
        "-c:a", "copy",
        "-c:v", "libx264", "-preset", "slow", "-crf", "18",
        "-c:s", "mov_text",
        str(output_path),
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    # C4: register the ffmpeg process so _cancel_job/_delete_job can kill it.
    # Without this, cancelling only deleted the job record while ffmpeg kept
    # burning in the background.
    if job_id is not None:
        with BURN_LOCK:
            BURN_PROCS[job_id] = proc
    try:
        _out, err = proc.communicate()
    finally:
        if job_id is not None:
            with BURN_LOCK:
                if BURN_PROCS.get(job_id) is proc:
                    BURN_PROCS.pop(job_id, None)
    if proc.returncode != 0:
        raise RuntimeError(f"ffmpeg exit {proc.returncode}: {err[-1500:]}")
    output_path.chmod(0o644)
    return output_path


# ---------------------------------------------------------------------------
# Novels (txt/epub) + manga/manhwa pages — on-device doc translation jobs
# ---------------------------------------------------------------------------

DOC_OUTPUT_EXTS = {
    "novel": {"txt": ".txt", "epub": ".epub"},
    "manga": {"zip": ".zip"},
}


def _doc_job_set(job_id, **kw):
    with DOC_LOCK:
        if job_id in DOC_JOBS:
            DOC_JOBS[job_id].update(kw)
    _jobs_save(force=kw.get("status") in ("done", "failed"))


def _run_doc_job(job_id, kind):
    from doc_translator import translate_txt, translate_epub, translate_manga_page

    def progress(p):
        _doc_job_set(job_id, progress=p,
                     stage_message=f"المعالجة... {p}%")

    try:
        _doc_job_set(job_id, status="working", stage_message="بدء المعالجة...")
        job = DOC_JOBS[job_id]
        input_path = Path(job["input_path"])
        output_name = job["output_name"]
        output_path = DOC_OUTPUTS_DIR / output_name
        src = job["source_lang"]
        tgt = job["target_lang"]

        if kind == "novel":
            fmt = job["input_format"]
            raw = input_path.read_bytes()
            if fmt == "txt":
                out = translate_txt(raw, src, tgt, on_progress=progress)
            else:
                out = translate_epub(raw, src, tgt, on_progress=progress)
            output_path.write_bytes(out)
            output_path.chmod(0o644)
        else:
            import zipfile
            from concurrent.futures import ThreadPoolExecutor, as_completed
            pages = job["pages"]  # list of (name, data)
            out_zip = zipfile.ZipFile(str(output_path), "w", zipfile.ZIP_DEFLATED)
            total = max(1, len(pages))
            n_workers = min(4, total)
            done = 0
            try:
                if n_workers <= 1:
                    for i, (name, data) in enumerate(pages):
                        new = translate_manga_page(data, src, tgt)
                        out_zip.writestr(name, new)
                        done += 1
                        progress(int(done * 100 / total))
                else:
                    results: dict = {}
                    with ThreadPoolExecutor(max_workers=n_workers) as pool:
                        futs = {
                            pool.submit(translate_manga_page, data, src, tgt): name
                            for name, data in pages
                        }
                        for fut in as_completed(futs):
                            name = futs[fut]
                            results[name] = fut.result()
                    for name, data in pages:
                        out_zip.writestr(name, results[name])
                        done += 1
                        progress(int(done * 100 / total))
            finally:
                out_zip.close()
            output_path.chmod(0o644)

        STATS["docs"] += 1
        _doc_job_set(job_id, status="done", progress=100,
                     stage_message="اكتملت الترجمة",
                     output_url=f"/doc-outputs/{output_name}",
                     finished_at=datetime.now().isoformat())
    except Exception as e:  # noqa: BLE001
        self_logger_error(job_id, e)


def self_logger_error(job_id, e):
    line = f"{datetime_now()} ERROR doc-{job_id}: {e}"
    LOG_BUFFER.append(line)
    print(line, flush=True)
    STATS["errors"] += 1
    _doc_job_set(job_id, status="failed", error=str(e),
                 finished_at=datetime.now().isoformat())


# ---------------------------------------------------------------------------
# HTTP handlers
# ---------------------------------------------------------------------------

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "VideoTranslator-S8/1.0"

    # ---- helpers ----

    def _send(
        self,
        code: int,
        body: bytes,
        ctype: str = "application/json; charset=utf-8",
        extra: dict | None = None,
    ):
        try:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Access-Control-Allow-Origin", "*")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()
            if body:
                self.wfile.write(body)
        except ConnectionError:
            self.close_connection = True

    def _json(self, code: int, obj, extra: dict | None = None):
        self._send(code, json.dumps(obj, ensure_ascii=False).encode("utf-8"), extra=extra)

    def _read_json(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
            if length > MAX_TEXT_BODY_BYTES:  # C5: early size limit
                LOG_BUFFER.append(f"{datetime_now()} reject json body too large: {length} bytes")
                return None
            return json.loads(self.rfile.read(length))
        except Exception:  # noqa: BLE001
            return None

    def _parse_multipart(self):
        ctype = self.headers.get("Content-Type", "")
        m = re.search(r"boundary=([^;]+)", ctype)
        if not m:
            return None
        boundary = m.group(1).strip().strip('"')
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_VIDEO_UPLOAD_BYTES:  # C5: early size limit
            LOG_BUFFER.append(f"{datetime_now()} reject multipart body too large: {length} bytes")
            return None
        raw = self.rfile.read(length)
        msg = BytesParser(policy=policy.default).parsebytes(
            b"Content-Type: multipart/form-data; boundary=" + boundary.encode() + b"\r\n\r\n" + raw
        )
        fields = {}
        files = []
        for part in msg.iter_parts():
            if part.get_content_disposition() != "form-data":
                continue
            name = part.get_param("name", header="content-disposition")
            filename = part.get_filename()
            if filename:
                files.append({"name": name, "filename": filename, "data": part.get_payload(decode=True) or b""})
            else:
                payload = part.get_payload(decode=True) or b""
                try:
                    fields[name] = payload.decode("utf-8")
                except UnicodeDecodeError:
                    fields[name] = payload.decode("utf-8", errors="replace")
        return {"fields": fields, "files": files}

    def _authorized(self) -> bool:
        """All protected requests require the shared token via the
        X-Auth-Token header ONLY. Query-string tokens are not accepted, so
        the secret never transits URLs or access logs. The comparison is
        constant-time and failures are fed into the global throttler."""
        given = self.headers.get("X-Auth-Token", "")
        ok = AUTH_TOKEN != "" and _const_eq(given, AUTH_TOKEN)
        ip = self.client_address[0]
        if ok:
            _auth_failure_reset(ip)
        else:
            _auth_failure_throttled(ip)
        return ok

    def _forbidden_response(self):
        """401 on ordinary failures, 429 with Retry-After once the brute-
        force window trips. Uniform JSON, no leakage."""
        if _auth_over_limit(self.client_address[0]):
            return self._json(429, {"error": "too many attempts"}, extra={"Retry-After": "30"})
        return self._json(401, {"error": "unauthorized"})

    def _send_file(self, fp: Path, ctype: str, name: str | None = None):
        """Stream a file to the client in chunks (no full read into RAM)."""
        size = fp.stat().st_size
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(size))
        self.send_header("Access-Control-Allow-Origin", "*")
        if name:
            self.send_header("Content-Disposition", f'attachment; filename="{name}"')
        self.end_headers()
        with open(fp, "rb") as fh:
            shutil.copyfileobj(fh, self.wfile, length=1024 * 1024)

    # ---- routes ----

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "*")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        sensitive = (path == "/" or path == "/dashboard" or path == "/logs"
                     or path == "/jobs" or path == "/doc-jobs" or path == "/relay"
                     or path == "/events" or path == "/deepl-status"
                     or path == "/deepl-usage"
                     or path == "/tunnel-url"
                     or path.startswith("/doc-outputs/") or path.startswith("/outputs/"))
        if sensitive and not self._authorized():
            return self._forbidden_response()
        if path == "/health":
            return self._json(200, {"status": "ok", "uptime_s": int(time.time() - SERVER_START)})
        if path == "/tunnel-url":
            url_file = Path(__file__).parent / "tunnel_url.txt"
            url = ""
            if url_file.exists():
                url = url_file.read_text().strip()
            return self._json(200, {"url": url})
        if path == "/languages":
            return self._json(200, LANGUAGES)
        if path == "/jobs":
            with BURN_LOCK:
                jobs = list(BURN_JOBS.values())
            return self._json(200, jobs)
        if path == "/doc-jobs":
            with DOC_LOCK:
                jobs = []
                for j in DOC_JOBS.values():
                    jj = dict(j)
                    jj.pop("pages", None)
                    jobs.append(jj)
            return self._json(200, jobs)
        if path.startswith("/doc-outputs/"):
            name = path[len("/doc-outputs/"):]
            if "/" in name or name in ("", "."):
                return self._json(404, {"error": "not found"})
            fp = DOC_OUTPUTS_DIR / name
            if not fp.exists():
                return self._json(404, {"error": "file not found"})
            STATS["downloads"] += 1
            ext = os.path.splitext(name)[1].lower()
            ctype = "application/zip" if ext == ".zip" else "application/epub+zip" \
                if ext == ".epub" else "text/plain; charset=utf-8"
            return self._send_file(fp, ctype)
        if path == "/logs":
            return self._json(200, {
                "lines": list(LOG_BUFFER),
                "uptime_s": int(time.time() - SERVER_START),
                "stats": STATS,
                "uploads": len(list(UPLOADS_DIR.glob("*"))),
                "outputs": len(list(OUTPUTS_DIR.glob("*"))),
            })
        if path == "/relay":
            hosts, port = _relay_hosts_snapshot()
            return self._json(200, {
                "hosts": hosts,
                "port": port,
                "last_error": _relay_last_error,
            })
        if path == "/events":
            return self._sse_stream()
        if path == "/deepl-status":
            key = _deepl_api_key()
            return self._json(200, {"key_set": bool(key), "key_preview": f"{key[:6]}...{key[-4:]}" if key else ""})
        if path == "/deepl-usage":
            try:
                usage = _deepl_usage()
            except Exception as e:  # noqa: BLE001
                return self._json(502, {"error": str(e)[:200]})
            return self._json(200, {"usage": usage})
        if path.startswith("/outputs/"):
            name = path[len("/outputs/"):]
            if "/" in name or name in ("", "."):
                return self._json(404, {"error": "not found"})
            fp = OUTPUTS_DIR / name
            if not fp.exists():
                return self._json(404, {"error": "file not found"})
            STATS["downloads"] += 1
            return self._send_file(fp, "video/mp4")
        if path == "/" or path == "/dashboard":
            return self._send(200, DASHBOARD_HTML.encode("utf-8"), "text/html; charset=utf-8")
        return self._json(404, {"error": "not found"})

    def do_DELETE(self):
        if not self._authorized():
            try:
                ln = int(self.headers.get("Content-Length", "0") or "0")
                if ln > 0:
                    self.rfile.read(ln)
            except Exception:
                pass
            return self._forbidden_response()
        path = urllib.parse.urlparse(self.path).path
        if path.startswith("/jobs/") and path.count("/") == 2:
            job_id = path.split("/")[2]
            return self._delete_job(job_id)
        return self._json(404, {"error": "not found"})

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        # C5: reject oversized bodies BEFORE reading them. The auth-failure
        # branch below drains the body, so checking here first is what makes
        # the rejection early instead of slurping a multi-GB body into RAM.
        try:
            _clen = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            _clen = 0
        _limit = MAX_VIDEO_UPLOAD_BYTES if path in ("/burn", "/translate-novel", "/translate-manga", "/video-ocr") else MAX_TEXT_BODY_BYTES
        if _clen > _limit:
            return self._json(413, {"error": "request too large", "limit_bytes": _limit})
        if not self._authorized():
            try:
                ln = int(self.headers.get("Content-Length", "0") or "0")
                if ln > 0:
                    self.rfile.read(ln)
            except Exception:
                pass
            return self._forbidden_response()
        if path == "/translate-batch":
            return self._translate_batch()
        if path == "/set-relay":
            body = self._read_json()
            if not body:
                return self._json(400, {"error": "invalid body"})
            hosts = body.get("hosts") or []
            port = body.get("port") or 8899
            if not hosts:
                return self._json(400, {"error": "missing hosts"})
            _relay_set(hosts, int(port))
            return self._json(200, {"ok": True, "hosts": hosts, "port": int(port)})
        if path == "/set-deepl-key":
            body = self._read_json()
            if not body:
                return self._json(400, {"error": "invalid body"})
            key = body.get("key") or ""
            if not key.strip():
                return self._json(400, {"error": "missing key"})
            _deepl_set_key(key.strip())
            return self._json(200, {"ok": True, "key": f"{key.strip()[:6]}...{key.strip()[-4:]}", "stored": _deepl_key_file().name})
        if path == "/deepl-status":
            key = _deepl_api_key()
            return self._json(200, {"key_set": bool(key), "key_preview": f"{key[:6]}...{key[-4:]}" if key else ""})
        if path == "/burn":
            return self._burn()
        if path == "/video-ocr":
            return self._video_ocr()
        if path.startswith("/jobs/") and path.endswith("/cancel"):
            job_id = path.split("/")[2]
            return self._cancel_job(job_id)
        if path == "/translate-novel":
            return self._translate_novel()
        if path == "/translate-manga":
            return self._translate_manga()
        if path == "/doc-delete":
            return self._doc_delete()
        if path == "/upload":
            # C3: the old 200 + empty jobs list was a false success. The
            # upload pipeline is NOT implemented on this (s8) server; the
            # working flow is on-device transcription, then
            # POST /translate-batch, then POST /burn.
            return self._json(501, {
                "error": "upload pipeline not implemented on this server",
                "detail": "use on-device transcription, then POST /translate-batch and POST /burn",
            })
        return self._json(404, {"error": "not found"})

    def _video_ocr(self):
        """Item 6: POST /video-ocr (multipart: video file + fields
        interval_sec, langs, max_frames). Returns timed on-screen-text
        segments: {"segments": [{start_ms, end_ms, text}], ...}."""
        form = self._parse_multipart()
        if not form:
            return self._json(400, {"error": "invalid multipart"})
        files = form["files"]
        if not files:
            return self._json(400, {"error": "no file"})
        try:
            interval = float(form["fields"].get("interval_sec") or 3)
        except ValueError:
            interval = 3
        interval = min(10.0, max(1.0, interval))
        try:
            max_frames = int(form["fields"].get("max_frames") or 120)
        except ValueError:
            max_frames = 120
        max_frames = min(400, max(10, max_frames))
        langs = str(form["fields"].get("langs") or "eng").strip() or "eng"
        video = files[0]
        ext = os.path.splitext(_safe_name(video["filename"]))[1] or ".mp4"
        job_id = uuid.uuid4().hex[:12]
        video_path = UPLOADS_DIR / f"ocr_{job_id}{ext}"
        video_path.write_bytes(video["data"])
        tmpdir = Path(tempfile.mkdtemp(prefix=f"ocr_{job_id}_"))
        try:
            cmd = [FFMPEG, "-y", "-v", "error", "-i", str(video_path),
                   "-vf", f"fps=1/{interval}", "-frames:v", str(max_frames),
                   str(tmpdir / "f%04d.png")]
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
            if proc.returncode != 0:
                return self._json(502, {"error": f"ffmpeg frame extract failed: {(proc.stderr or '').strip()[:200]}"})
            frames = sorted(tmpdir.glob("f*.png"))
            if not frames:
                return self._json(200, {"segments": [], "frames": 0, "interval_sec": interval})
            interval_ms = int(interval * 1000)
            timed = []
            for i, fp in enumerate(frames):
                try:
                    text = _ocr_frame_text(fp, langs)
                except Exception as e:  # noqa: BLE001
                    LOG_BUFFER.append(f"{datetime_now()} ocr frame {i} failed: {e}")
                    text = ""
                timed.append((i * interval_ms, text))
            segments = _ocr_merge(timed, interval_ms)
            return self._json(200, {"segments": segments, "frames": len(frames), "interval_sec": interval})
        except Exception as e:  # noqa: BLE001
            self._record_error(f"video-ocr: {e}")
            return self._json(502, {"error": str(e)[:300]})
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
            try:
                video_path.unlink(missing_ok=True)
            except OSError:
                pass

def _translate_batch_multi(segments: list, src: str, langs: list) -> dict:
    """Item 3: translate the same segments into each language in `langs`.

    One transcription serves every language — no re-transcription.
    Returns {lang: {segment_id: translated_text}}.
    """
    out: dict = {}
    for lang in langs:
        out[lang] = translate_segments(segments, src, lang)
    return out


    def _translate_batch(self):
        body = self._read_json()
        if not body:
            return self._json(400, {"error": "invalid json"})
        source_lang = str(body.get("source_lang") or "auto")
        target_lang = str(body.get("target_lang") or "ar")
        segments = body.get("segments") or []
        if not isinstance(segments, list) or not segments:
            return self._json(400, {"error": "no segments"})
        # Item 3: optional multi-language request. target_langs wins
        # when present; otherwise the legacy single target_lang applies.
        raw_langs = body.get("target_langs")
        if isinstance(raw_langs, list) and raw_langs:
            target_langs = []
            for _l in raw_langs:
                _ls = str(_l or "").strip()
                if _ls and _ls not in target_langs:
                    target_langs.append(_ls)
        else:
            target_langs = [target_lang]
        multi = len(target_langs) > 1 or isinstance(raw_langs, list)
        for _ in target_langs:
            if not _acquire_translate_token():
                # Tell the client how long to wait: one token refills every
                # 1/8 s, so the bucket can serve again within ~1 s.
                return self._json(429, {"error": "rate limited, try again shortly"},
                                  extra={"Retry-After": "1"})
        # H11: raw-segment dumps are OFF by default (RAW_EN_DUMP=1 to enable).
        # They store full video transcripts on the server disk.
        if RAW_EN_ENABLED:
            raw_path = RAW_EN_DIR / f"{datetime.now().strftime('%Y%m%d_%H%M%S')}_{target_lang}.json"
            raw_path.write_text(json.dumps(segments, ensure_ascii=False, indent=1), encoding="utf-8")
            self.log_message("RAW-EN %d segments %s src=%s", len(segments), raw_path.name, source_lang)
        try:
            by_lang = _translate_batch_multi(segments, source_lang, target_langs)
            STATS["translations"] += 1
            STATS["segments"] += sum(len(t) for t in by_lang.values())
        except Exception as e:  # noqa: BLE001
            self._record_error(f"translate-batch: {e}")
            return self._json(502, {"error": str(e)})
        if not multi:
            # Legacy single-language response (unchanged shape).
            translated = by_lang[target_langs[0]]
            results = [{"id": iid, "text": translated.get(iid, "")} for iid in translated]
            return self._json(200, {"translations": results})
        out = {
            lang: [{"id": iid, "text": tr.get(iid, "")} for iid in tr]
            for lang, tr in by_lang.items()
        }
        return self._json(200, {"translations_by_lang": out})

    def _burn(self):
        form = self._parse_multipart()
        if not form:
            return self._json(400, {"error": "invalid multipart"})
        target_lang = str(form["fields"].get("target_lang") or "ar")
        source_lang = str(form["fields"].get("source_lang") or "auto")
        job_id = str(form["fields"].get("job_id") or uuid.uuid4().hex[:12])
        srt_text = str(form["fields"].get("srt") or "")
        # Optional client subtitle style (JSON): validated inside
        # _subtitle_style; a bad value is ignored, never fatal.
        style = None
        raw_style = form["fields"].get("subtitle_style")
        if raw_style:
            try:
                parsed = json.loads(raw_style)
                if isinstance(parsed, dict):
                    style = parsed
            except Exception:
                style = None
        files = form["files"]
        if not files:
            return self._json(400, {"error": "no files provided"})
        if not srt_text.strip():
            return self._json(400, {"error": "no srt provided"})

        video = files[0]
        ext = os.path.splitext(_safe_name(video["filename"]))[1] or ".mp4"
        video_path = UPLOADS_DIR / f"{job_id}{ext}"
        video_path.write_bytes(video["data"])

        output_name = f"{job_id}_burned.mp4"
        output_path = OUTPUTS_DIR / output_name
        now = datetime.now()
        with BURN_LOCK:
            BURN_JOBS[job_id] = {
                "id": job_id,
                "filename": _safe_name(video["filename"]),
                "source_lang": source_lang,
                "target_lang": target_lang,
                "quality": "fast",
                "status": "burning",
                "progress": 75,
                "stage_message": "حرق الترجمة على الخادم...",
                "error": None,
                "output_url": None,
                "created_at": now.isoformat(),
                "finished_at": None,
            }
        _jobs_save(force=True)

        def worker():
            try:
                burn_srt(video_path, srt_text, target_lang, output_path, job_id=job_id, style=style)
                with BURN_LOCK:
                    job = BURN_JOBS.get(job_id)
                    if job and job.get("status") != "canceled":
                        job.update(
                            status="done",
                            progress=100,
                            stage_message="اكتملت الترجمة",
                            output_url=f"/outputs/{output_name}",
                            finished_at=datetime.now().isoformat(),
                        )
                        STATS["burns"] += 1
                        _jobs_save(force=True)
                        try:
                            sse_broadcast("job-update", json.dumps(job, ensure_ascii=False))
                        except Exception:
                            pass
            except Exception as e:  # noqa: BLE001
                with BURN_LOCK:
                    job = BURN_JOBS.get(job_id)
                    if job and job.get("status") != "canceled":
                        job.update(
                            status="failed",
                            error=str(e),
                            finished_at=datetime.now().isoformat(),
                        )
                        self._record_error(f"burn {job_id}: {e}")
                        _jobs_save(force=True)
                        try:
                            sse_broadcast("job-update", json.dumps(job, ensure_ascii=False))
                        except Exception:
                            pass

        threading.Thread(target=worker, daemon=True).start()
        try:
            sse_broadcast("job-update", json.dumps(BURN_JOBS.get(job_id, {}), ensure_ascii=False))
        except Exception:
            pass
        return self._json(200, {"job_id": job_id, "status": "burning"})

    def _translate_novel(self):
        form = self._parse_multipart()
        if not form:
            return self._json(400, {"error": "invalid multipart"})
        source_lang = str(form["fields"].get("source_lang") or "auto")
        target_lang = str(form["fields"].get("target_lang") or "ar")
        files = form["files"]
        if not files:
            return self._json(400, {"error": "no file"})
        f = files[0]
        name = _safe_name(f["filename"])
        ext = os.path.splitext(name)[1].lower()
        if ext not in (".txt", ".epub"):
            return self._json(400, {"error": "only .txt or .epub supported"})
        job_id = uuid.uuid4().hex[:12]
        input_path = DOC_INPUTS_DIR / f"{job_id}{ext}"
        input_path.write_bytes(f["data"])
        output_base = f"{job_id}_{target_lang}"
        with DOC_LOCK:
            DOC_JOBS[job_id] = {
                "id": job_id, "type": "novel", "filename": name,
                "source_lang": source_lang, "target_lang": target_lang,
                "status": "queued", "progress": 0,
                "stage_message": "في الانتظار...", "error": None,
                "output_url": None, "output_name": f"{output_base}.{ext[1:]}",
                "input_path": str(input_path), "input_format": ext[1:],
                "created_at": datetime.now().isoformat(), "finished_at": None,
            }
        _jobs_save(force=True)
        threading.Thread(target=_run_doc_job, args=(job_id, "novel"), daemon=True).start()
        return self._json(200, {"job_id": job_id, "status": "queued"})

    def _translate_manga(self):
        form = self._parse_multipart()
        if not form:
            return self._json(400, {"error": "invalid multipart"})
        source_lang = str(form["fields"].get("source_lang") or "en")
        target_lang = str(form["fields"].get("target_lang") or "ar")
        files = form["files"]
        if not files:
            return self._json(400, {"error": "no images"})
        import zipfile as _zf
        pages = []
        name = ""
        for f in files:
            fname = _safe_name(f["filename"])
            ext = os.path.splitext(fname)[1].lower()
            if ext in (".png", ".jpg", ".jpeg", ".webp", ".bmp"):
                pages.append((fname or f"page_{len(pages)}.png", f["data"]))
            elif ext == ".zip":
                name = fname
                with _zf.ZipFile(io.BytesIO(f["data"])) as z:
                    for n in z.namelist():
                        if n.lower().endswith((".png", ".jpg", ".jpeg", ".webp", ".bmp")):
                            pages.append((os.path.basename(n), z.read(n)))
        if not pages:
            return self._json(400, {"error": "no supported images found"})
        job_id = uuid.uuid4().hex[:12]
        with DOC_LOCK:
            DOC_JOBS[job_id] = {
                "id": job_id, "type": "manga", "filename": name or f"{len(pages)} صفحة",
                "source_lang": source_lang, "target_lang": target_lang,
                "status": "queued", "progress": 0,
                "stage_message": "في الانتظار...", "error": None,
                "output_url": None, "output_name": f"{job_id}_{target_lang}.zip",
                "input_path": "", "input_format": "zip", "pages": pages,
                "page_count": len(pages),
                "created_at": datetime.now().isoformat(), "finished_at": None,
            }
        _jobs_save(force=True)
        threading.Thread(target=_run_doc_job, args=(job_id, "manga"), daemon=True).start()
        return self._json(200, {"job_id": job_id, "status": "queued", "pages": len(pages)})

    def _doc_delete(self):
        body = self._read_json()
        if not body or not body.get("id"):
            return self._json(400, {"error": "missing id"})
        job_id = str(body["id"])
        with DOC_LOCK:
            job = DOC_JOBS.pop(job_id, None)
        if job:
            try:
                Path(job.get("input_path") or "").unlink(missing_ok=True)
            except Exception:  # noqa: BLE001
                pass
            try:
                (DOC_OUTPUTS_DIR / (job.get("output_name") or "")).unlink(missing_ok=True)
            except Exception:  # noqa: BLE001
                pass
        _jobs_save(force=True)
        return self._json(200, {"ok": True})

    def _cancel_job(self, job_id: str):
        with BURN_LOCK:
            job = BURN_JOBS.get(job_id)
        if not job:
            return self._json(404, {"error": "job not found"})
        with BURN_LOCK:
            BURN_JOBS[job_id].update(
                status="canceled",
                stage_message="أُلغيت المعالجة",
                finished_at=datetime.now().isoformat(),
            )
        with BURN_LOCK:
            proc = BURN_PROCS.pop(job_id, None)
        if proc and proc.poll() is None:
            try:
                proc.kill()
            except Exception:
                pass
        _cleanup_job_files(job_id)
        try:
            sse_broadcast("job-update", json.dumps(BURN_JOBS.get(job_id, {}), ensure_ascii=False))
        except Exception:
            pass
        _jobs_save(force=True)
        return self._json(200, {"ok": True})

    def _delete_job(self, job_id: str):
        with BURN_LOCK:
            job = BURN_JOBS.pop(job_id, None)
        if not job:
            return self._json(404, {"error": "job not found"})
        with BURN_LOCK:
            proc = BURN_PROCS.pop(job_id, None)
        if proc and proc.poll() is None:
            try:
                proc.kill()
            except Exception:
                pass
        _cleanup_job_files(job_id)
        _jobs_save(force=True)
        return self._json(200, {"ok": True})

    def _sse_stream(self):
        """Long-lived SSE connection that pushes job updates to the client."""
        q = _sse_queue()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        try:
            self.wfile.write(b"event: connected\ndata: {}\n\n")
            self.wfile.flush()
            while True:
                try:
                    chunk = q.get(timeout=30)
                    self.wfile.write(chunk)
                    self.wfile.flush()
                except Exception:
                    self.wfile.write(b": keepalive\n\n")
                    self.wfile.flush()
        except (BrokenPipeError, OSError):
            pass
        finally:
            with _sse_lock:
                try:
                    _sse_clients.remove(q)
                except ValueError:
                    pass

    def log_message(self, fmt, *args):
        try:
            ip = self.client_address[0]
            rendered = fmt % args
            # Never let a query string (e.g. a stray ?token=) reach logs:
            # request lines are logged path-only.
            m = re.search(
                r'"(GET|POST|DELETE|HEAD|PUT|OPTIONS) ([^ ?]+)\?[^"]*"', rendered
            )
            if m:
                rendered = (
                    rendered[: m.start()]
                    + f'"{m.group(1)} {m.group(2)}"'
                    + rendered[m.end():]
                )
            line = f"{datetime_now()} {ip} {rendered}"
            LOG_BUFFER.append(line)
            print(line, flush=True)
        except Exception as e:  # noqa: BLE001
            print(f"log_error: {e}", flush=True)

    def _record_error(self, msg: str):
        STATS["errors"] += 1
        line = f"{datetime_now()} ERROR {msg}"
        LOG_BUFFER.append(line)
        print(line, flush=True)


DASHBOARD_HTML = """<!DOCTYPE html>
<html lang="ar" dir="rtl">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>لوحة خادم المترجم</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body { font-family: "Noto Naskh Arabic", "Segoe UI", Tahoma, sans-serif; background: #0f172a; color: #e2e8f0; padding: 16px; }
  h1 { font-size: 22px; margin-bottom: 4px; }
  .sub { color: #94a3b8; font-size: 13px; margin-bottom: 16px; }
  .cards { display: grid; grid-template-columns: repeat(auto-fit, minmax(140px, 1fr)); gap: 10px; margin-bottom: 16px; }
  .card { background: #1e293b; border: 1px solid #334155; border-radius: 10px; padding: 12px; text-align: center; }
  .card .num { font-size: 24px; font-weight: 800; }
  .card .lbl { font-size: 12px; color: #94a3b8; margin-top: 2px; }
  .card.green .num { color: #4ade80; } .card.blue .num { color: #60a5fa; }
  .card.amber .num { color: #fbbf24; } .card.red .num { color: #f87171; }
  .panel { background: #1e293b; border: 1px solid #334155; border-radius: 10px; padding: 12px; margin-bottom: 16px; }
  .panel h2 { font-size: 15px; margin-bottom: 8px; color: #cbd5e1; }
  table { width: 100%; border-collapse: collapse; font-size: 13px; }
  th, td { text-align: right; padding: 6px 8px; border-bottom: 1px solid #334155; }
  th { color: #94a3b8; font-weight: 600; }
  td.time { color: #64748b; direction: ltr; white-space: nowrap; }
  td.err { color: #f87171; }
  .dot { display: inline-block; width: 9px; height: 9px; border-radius: 50%; background: #4ade80; margin-left: 6px; }
  #status { font-weight: 700; }
  #log { max-height: 60vh; overflow-y: auto; }
</style>
</head>
<body>
  <h1>لوحة خادم المترجم <span id="status"></span></h1>
  <div class="sub" id="uptime">...</div>

  <div class="cards">
    <div class="card blue"><div class="num" id="s-trans">-</div><div class="lbl">عمليات الترجمة</div></div>
    <div class="card blue"><div class="num" id="s-seg">-</div><div class="lbl">مقطع مترجم</div></div>
    <div class="card green"><div class="num" id="s-burn">-</div><div class="lbl">عمليات الحرق</div></div>
    <div class="card green"><div class="num" id="s-dl">-</div><div class="lbl">تنزيلات</div></div>
    <div class="card amber"><div class="num" id="s-up">-</div><div class="lbl">ملفات مرفوعة</div></div>
    <div class="card amber"><div class="num" id="s-out">-</div><div class="lbl">ملفات ناتجة</div></div>
    <div class="card red"><div class="num" id="s-err">-</div><div class="lbl">أخطاء</div></div>
  </div>

  <div class="panel">
    <h2>السجل المباشر</h2>
    <table>
      <thead><tr><th style="width:90px">الوقت</th><th>الحدث</th></tr></thead>
      <tbody id="log"></tbody>
    </table>
  </div>

<script>
const esc = (s) => s.replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function fmtUptime(s) {
  const d = Math.floor(s/86400), h = Math.floor(s%86400/3600), m = Math.floor(s%3600/60);
  return 'يعمل منذ ' + (d ? d + ' يوم ' : '') + h + ' ساعة ' + m + ' دقيقة';
}
async function refresh() {
  try {
    const r = await fetch('/logs');
    const j = await r.json();
    document.getElementById('status').innerHTML = '<span class="dot"></span>متصل';
    document.getElementById('uptime').textContent = fmtUptime(j.uptime_s) + ' — الخادم يستجيب';
    document.getElementById('s-trans').textContent = j.stats.translations;
    document.getElementById('s-seg').textContent = j.stats.segments;
    document.getElementById('s-burn').textContent = j.stats.burns;
    document.getElementById('s-dl').textContent = j.stats.downloads;
    document.getElementById('s-up').textContent = j.uploads;
    document.getElementById('s-out').textContent = j.outputs;
    document.getElementById('s-err').textContent = j.stats.errors;
    const tbody = document.getElementById('log');
    const rows = j.lines.slice(-80).reverse().map((l) => {
      const parts = l.split(' ');
      const time = parts.length >= 2 ? parts[0] + ' ' + parts[1] : l;
      const rest = parts.slice(2).join(' ');
      const isErr = /ERROR|400|404|500|502/.test(rest);
      return '<tr><td class="time">' + esc(time) + '</td><td class="' + (isErr ? 'err' : '') + '">' + esc(rest) + '</td></tr>';
    }).join('');
    tbody.innerHTML = rows;
  } catch (e) {
    document.getElementById('status').innerHTML = '<span class="dot" style="background:#f87171"></span>غير متصل';
    document.getElementById('uptime').textContent = 'تعذر الاتصال بالخادم';
  }
}
refresh();
setInterval(refresh, 2000);
</script>
</body>
</html>"""


def main():
    ThreadingHTTPServer.allow_reuse_address = True
    _jobs_load()  # restore job history from jobs.json (Item 2)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"S8 server listening on 0.0.0.0:{PORT}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
