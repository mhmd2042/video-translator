import asyncio
import concurrent.futures
import logging
import os
import re
import subprocess
import tempfile
import threading
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from typing import Optional



logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("pipeline")

DATA_DIR = Path(os.environ.get("DATA_DIR", "./data"))
DATA_DIR.mkdir(parents=True, exist_ok=True)
UPLOADS_DIR = DATA_DIR / "uploads"
OUTPUTS_DIR = DATA_DIR / "outputs"
UPLOADS_DIR.mkdir(parents=True, exist_ok=True)
OUTPUTS_DIR.mkdir(parents=True, exist_ok=True)

WHISPER_MODEL_NAME = os.environ.get("WHISPER_MODEL", "base")
WHISPER_DEVICE = os.environ.get("WHISPER_DEVICE", "cpu")
WHISPER_COMPUTE = os.environ.get("WHISPER_COMPUTE_TYPE", "int8")

# Google Translate unofficial endpoint (free, no API key). Disable with 0.
GOOGLE_TRANSLATE_ENABLED = os.environ.get("GOOGLE_TRANSLATE_ENABLED", "1") == "1"

_demucs_model = None
_demucs_lock = threading.Lock()

FFMPEG = os.environ.get("FFMPEG_PATH", "ffmpeg")
FFPROBE = os.environ.get("FFPROBE_PATH", "ffprobe")

# Hardware-accelerated encode device (AMD VCE / Intel QSV via VAAPI). Set to "" to disable.
VAAPI_DEVICE = os.environ.get("VAAPI_DEVICE", "/dev/dri/renderD128")

SUBTITLE_STYLE = (
    "FontName={font},FontSize=18,PrimaryColour=&H00FFFFFF,"
    "SecondaryColour=&H000000FF,OutlineColour=&H80000000,BackColour=&H80000000,"
    "Bold=0,Italic=0,BorderStyle=1,Outline=2,Shadow=1,Alignment=2,MarginV=24"
)

# Languages that need an RTL / Arabic glyph font
RTL_LANGUAGES = {"ar", "fa", "ur", "he", "ps", "sd", "ug"}

# Directory of .ttf fonts to feed libass directly (helps Android/Termux where
# fontconfig is missing). Empty string = rely on the system fontconfig.
FONTS_DIR = os.environ.get("FONTS_DIR", "")


def _subtitle_style(target_lang: str) -> str:
    font = "Noto Sans Arabic" if target_lang in RTL_LANGUAGES else "DejaVu Sans"
    return SUBTITLE_STYLE.format(font=font)


# Model per quality mode: fast = lighter/faster, pro = more accurate.
QUALITY_MODEL = {
    "fast": os.environ.get("WHISPER_MODEL_FAST", "base"),
    "pro": os.environ.get("WHISPER_MODEL_PRO", "small"),
}
DEFAULT_MODEL = os.environ.get("WHISPER_MODEL", QUALITY_MODEL["fast"])

_model: dict = {}
_model_lock = threading.Lock()


def get_model(quality: str = "fast") -> "WhisperModel":
    from faster_whisper import WhisperModel

    model_name = QUALITY_MODEL.get(quality, QUALITY_MODEL["fast"])
    with _model_lock:
        if model_name not in _model:
            logger.info("Loading whisper model %s ...", model_name)
            _model[model_name] = WhisperModel(
                model_name,
                device=WHISPER_DEVICE,
                compute_type=WHISPER_COMPUTE,
            )
            logger.info("Whisper model %s loaded.", model_name)
        return _model[model_name]


@dataclass
class Job:
    id: str
    filename: str
    source_lang: str
    target_lang: str
    quality: str = "fast"  # fast|pro
    status: str = "queued"  # queued|separating|transcribing|translating|burning|done|failed|canceled
    progress: int = 0
    stage_message: str = "في قائمة الانتظار"
    error: Optional[str] = None
    output_url: Optional[str] = None
    input_path: Optional[str] = None
    created_at: str = field(default_factory=lambda: datetime.now().isoformat())
    finished_at: Optional[str] = None
    canceled: bool = False
    cancel_event: threading.Event = field(
        default_factory=threading.Event, repr=False
    )

    def to_dict(self):
        return {
            "id": self.id,
            "filename": self.filename,
            "source_lang": self.source_lang,
            "target_lang": self.target_lang,
            "quality": self.quality,
            "status": self.status,
            "progress": self.progress,
            "stage_message": self.stage_message,
            "error": self.error,
            "output_url": self.output_url,
            "created_at": self.created_at,
            "finished_at": self.finished_at,
        }


class JobCancelled(Exception):
    """Raised inside a job thread when the job has been cancelled."""


# ----------------------------------------------------------------------------
# Translation (Argos Translate, offline & free)
# ----------------------------------------------------------------------------

_translator_installed: dict = {}
_translator_lock = threading.Lock()

ARGOS_CODES = {
    "ar": "ar", "de": "de", "el": "el", "en": "en", "es": "es", "fr": "fr",
    "hi": "hi", "it": "it", "ja": "ja", "ko": "ko", "nl": "nl", "pl": "pl",
    "pt": "pt", "ru": "ru", "tr": "tr", "uk": "uk", "vi": "vi", "zh": "zh",
    "az": "az", "bg": "bg", "bn": "bn", "cs": "cs", "da": "da", "et": "et",
    "fa": "fa", "fi": "fi", "ga": "ga", "he": "he", "hr": "hr", "hu": "hu",
    "id": "id", "is": "is", "kk": "kk", "lt": "lt", "lv": "lv", "ms": "ms",
    "ro": "ro", "sk": "sk", "sl": "sl", "sq": "sq", "sv": "sv", "ta": "ta",
    "th": "th", "tl": "tl", "ur": "ur", "uz": "uz",
}


def _get_translator(src: str, tgt: str):
    """Return an Argos translator for the given pair (installs packages on demand,
    pivoting through English when no direct package exists)."""
    from argostranslate import package, translate

    key = f"{src}->{tgt}"
    with _translator_lock:
        if key in _translator_installed:
            return _translator_installed[key]

        installed = {p.code: p for p in translate.get_installed_languages()}
        src_lang = installed.get(src)
        has_pair = src_lang is not None and any(
            getattr(getattr(t, "to_lang", None), "code", None) == tgt
            for t in src_lang.translations_from
        )
        if not has_pair:
            available = package.get_available_packages()
            by_pair = {(p.from_code, p.to_code): p for p in available}

            def have(a: str, b: str) -> bool:
                return (a, b) in by_pair

            # figure out the packages we need (direct, or via English)
            to_install = []
            if have(src, tgt):
                to_install.append(by_pair[(src, tgt)])
            else:
                if src != "en" and not have(src, "en"):
                    raise ValueError(
                        f"لا يوجد مسار ترجمة متاح من {src} إلى {tgt} في Argos Translate"
                    )
                if tgt != "en" and not have("en", tgt):
                    raise ValueError(
                        f"لا يوجد مسار ترجمة متاح من {src} إلى {tgt} في Argos Translate"
                    )
                if src != "en":
                    to_install.append(by_pair[(src, "en")])
                if tgt != "en":
                    to_install.append(by_pair[("en", tgt)])

            for pkg in to_install:
                path = pkg.download()
                package.install_from_path(path)

            installed = {p.code: p for p in translate.get_installed_languages()}
            src_lang = installed.get(src)
            if src_lang is None:
                raise ValueError(f"لغة المصدر غير مدعومة: {src}")

        tr = next(
            (
                t
                for t in src_lang.translations_from
                if getattr(getattr(t, "to_lang", None), "code", None) == tgt
            ),
            None,
        )
        if tr is None:
            raise ValueError(f"الترجمة من {src} إلى {tgt} غير مدعومة")
        _translator_installed[key] = tr
        return tr


def _translate_google(text: str, src: str, tgt: str) -> str:
    """Translate via the free Google Translate endpoint (better quality)."""
    import json
    import urllib.parse
    import urllib.request

    if not GOOGLE_TRANSLATE_ENABLED:
        raise RuntimeError("Google translate disabled")

    url = (
        "https://translate.googleapis.com/translate_a/single"
        "?client=gtx&dt=t"
        f"&sl={urllib.parse.quote(src)}&tl={urllib.parse.quote(tgt)}"
        f"&q={urllib.parse.quote(text)}"
    )
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return "".join(seg[0] for seg in data[0] if seg and seg[0])


_translate_cache: dict = {}
_translate_lock = threading.Lock()
_argos_translate_lock = threading.Lock()


def translate_text(text: str, src: str, tgt: str) -> str:
    if src == tgt:
        return text
    # nothing meaningful to translate (music, pure punctuation, silence labels)
    if not text.strip() or not re.search(r"[^\W\d_]", text, re.UNICODE):
        return text

    key = f"{src}|{tgt}|{text}"
    with _translate_lock:
        if key in _translate_cache:
            return _translate_cache[key]

    # Primary: Google Translate (free, better quality). Retry transient failures.
    last_err: Optional[Exception] = None
    for attempt in range(3):
        try:
            out = _translate_google(text, src, tgt)
            if out and out.strip():
                with _translate_lock:
                    _translate_cache[key] = out
                return out
        except Exception as e:  # noqa: BLE001
            last_err = e
            logger.warning(
                "Google translate attempt %d failed (%s), retrying...", attempt + 1, e
            )
    if last_err is not None:
        logger.warning("Google translate failed (%s), falling back to Argos", last_err)
    # Fallback: Argos Translate (offline, not thread-safe so serialized).
    with _argos_translate_lock:
        if src in ARGOS_CODES and tgt in ARGOS_CODES:
            tr = _get_translator(ARGOS_CODES[src], ARGOS_CODES[tgt])
            out = tr.translate(text)
            with _translate_lock:
                _translate_cache[key] = out
            return out
        raise ValueError("لا يوجد محرك ترجمة متاح لهذا الزوج من اللغات")


# ----------------------------------------------------------------------------
# SRT helpers
# ----------------------------------------------------------------------------

def format_ts(seconds: float) -> str:
    ms = int(round((seconds - int(seconds)) * 1000))
    s = int(seconds) % 60
    m = int(seconds) // 60 % 60
    h = int(seconds) // 3600
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def _seg_timing(seg):
    """Precise timing from word-level timestamps when available, else segment bounds."""
    words = getattr(seg, "words", None) or []
    if words:
        start = min(float(w.start) for w in words)
        end = max(float(w.end) for w in words)
    else:
        start = float(seg.start)
        end = float(seg.end)
    # lead the subtitle slightly (srt times can feel late); never go negative
    return max(0.0, start - 0.10), max(start + 0.30, end + 0.15)


def build_srt(segments, translated: list[str]) -> str:
    lines = []
    for i, (seg, text) in enumerate(zip(segments, translated), start=1):
        start, end = _seg_timing(seg)
        lines.append(f"{i}\n{format_ts(start)} --> {format_ts(end)}\n{text.strip()}\n")
    return "\n".join(lines)


# ----------------------------------------------------------------------------
# ffmpeg helpers
# ----------------------------------------------------------------------------

def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    logger.info("Running: %s", " ".join(cmd))
    return subprocess.run(cmd, check=True, capture_output=True, **kw)


def extract_audio(video_path: Path, wav_path: Path, sample_rate: int = 16000):
    run([
        FFMPEG, "-y", "-i", str(video_path),
        "-vn", "-acodec", "pcm_s16le", "-ar", str(sample_rate), "-ac", "1",
        str(wav_path),
    ])


def separate_vocals(wav_path: Path, out_dir: Path, progress_cb=None):
    """Separate vocals from music using Demucs (htdemucs). Returns path to vocals wav."""
    global _demucs_model
    with _demucs_lock:
        if _demucs_model is None:
            logger.info("Loading Demucs model ...")
            from demucs.pretrained import get_model
            from demucs.apply import apply_model
            _demucs_model = get_model("htdemucs")
            logger.info("Demucs model loaded.")
        model = _demucs_model

    import torch
    from demucs.audio import AudioFile, save_audio

    if progress_cb:
        progress_cb(0)

    af = AudioFile(str(wav_path))
    sr = af.samplerate()
    wav = af.read(streams=0, samplerate=44100)
    if wav.dim() == 1:
        wav = wav[None]
    if wav.shape[0] == 1:
        wav = wav.repeat(2, 1)
    if torch.cuda.is_available():
        model.cuda()
        wav = wav.cuda()

    ref = wav.mean(0)
    wav = (wav - ref.mean()) / ref.std()
    sources = apply_model(model, wav[None])[0]
    sources = sources * ref.std() + ref.mean()

    # index of the vocals stem (model.sources.index('vocals'))
    vocals = sources[model.sources.index("vocals")].cpu()
    if progress_cb:
        progress_cb(0.5)

    out_path = out_dir / "vocals.wav"
    save_audio(vocals, str(out_path), samplerate=sr)
    if progress_cb:
        progress_cb(1)
    return out_path


def probe_duration(video_path: Path) -> float:
    out = run([
        FFPROBE, "-v", "error", "-show_entries", "format=duration",
        "-of", "default=noprint_wrappers=1:nokey=1", str(video_path),
    ])
    return float(out.stdout.strip())


def burn_subtitles(
    video_path: Path,
    srt_path: Path,
    output_path: Path,
    target_lang: str,
    cancel_event: Optional[threading.Event] = None,
):
    """Burn .srt subtitles into the video using hardware (VAAPI) encode with software fallback."""
    video_abs = str(video_path.resolve())
    srt_abs = str(srt_path.resolve())
    out_abs = str(output_path.resolve())
    srt_for_filter = srt_abs.replace("\\", "/").replace(":", "\\:")
    escaped = srt_for_filter.replace("'", "\\'")
    fontsdir = f":fontsdir={FONTS_DIR}" if FONTS_DIR else ""
    vf = (
        f"subtitles='{escaped}'{fontsdir}:force_style='{_subtitle_style(target_lang)}'"
        ",format=nv12,hwupload"
    )

    def _run(cmd: list) -> None:
        if cancel_event and cancel_event.is_set():
            raise JobCancelled()
        proc = subprocess.Popen(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        )
        while proc.poll() is None:
            if cancel_event and cancel_event.is_set():
                proc.kill()
                proc.wait()
                raise JobCancelled()
            if cancel_event:
                cancel_event.wait(0.3)
            else:
                import time

                time.sleep(0.3)
        if proc.returncode != 0:
            _out, _err = proc.communicate()
            raise subprocess.CalledProcessError(proc.returncode, cmd, _out, _err)

    # Try hardware encode first (much faster on weak CPUs with AMD VCE / Intel QSV)
    if VAAPI_DEVICE and Path(VAAPI_DEVICE).exists():
        try:
            _run([
                FFMPEG, "-y",
                "-hwaccel", "vaapi",
                "-hwaccel_device", VAAPI_DEVICE,
                "-i", video_abs,
                "-vf", vf,
                "-c:v", "h264_vaapi", "-preset", "fast",
                "-c:a", "copy",
                out_abs,
            ])
            logger.info("Burned subtitles using VAAPI hardware encoder.")
            return
        except subprocess.CalledProcessError as e:
            logger.warning("VAAPI burn failed (%s), falling back to software x264", e)

    vf_sw = f"subtitles='{escaped}'{fontsdir}:force_style='{_subtitle_style(target_lang)}'"
    _run([
        FFMPEG, "-y", "-i", video_abs,
        "-vf", vf_sw,
        "-map", "0:v:0", "-map", "0:a:0?",
        "-c:a", "copy",
        "-c:v", "libx264", "-preset", "faster", "-crf", "23",
        "-c:s", "mov_text",
        out_abs,
    ])


# ----------------------------------------------------------------------------
# Main pipeline (runs inside a thread pool executor)
# ----------------------------------------------------------------------------

def process_job(job: Job, broadcast):
    """Process one video end-to-end. `broadcast` sends progress to clients."""
    try:
        _check_canceled(job)
        _update(job, "transcribing", 5, "استخراج الصوت...", broadcast)
        with tempfile.TemporaryDirectory(dir=UPLOADS_DIR) as tmp:
            tmp_dir = Path(tmp)
            wav_path = tmp_dir / "audio.wav"
            srt_path = tmp_dir / "subs.srt"
            output_name = f"{job.id}_{Path(job.filename).stem}_translated.mp4"
            output_path = OUTPUTS_DIR / output_name

            if job.quality == "pro":
                _update(job, "separating", 8, "فصل الصوت عن الموسيقى (Demucs)...", broadcast)
                extract_audio(job.input_path, tmp_dir / "full.wav", sample_rate=44100)
                separate_vocals(
                    tmp_dir / "full.wav",
                    tmp_dir,
                    progress_cb=lambda p: _update(
                        job, "separating", 8 + int(p * 10),
                        "فصل الصوت عن الموسيقى...", broadcast,
                    ),
                )
                # downsample separated vocals to 16k mono for whisper
                run([
                    FFMPEG, "-y", "-i", str(tmp_dir / "vocals.wav"),
                    "-ac", "1", "-ar", "16000", "-acodec", "pcm_s16le",
                    str(wav_path),
                ])
            else:
                extract_audio(job.input_path, wav_path)

            _check_canceled(job)
            _update(job, "transcribing", 20, "جارٍ التفريغ الصوتي بالذكاء الاصطناعي...", broadcast)
            model = get_model(job.quality)
            whisper_lang = None if job.source_lang in ("auto", "", None) else job.source_lang
            segments_iter, info = model.transcribe(
                str(wav_path),
                language=whisper_lang,
                vad_filter=True,
                vad_parameters={
                    "min_silence_duration_ms": 250,
                    "speech_pad_ms": 300,
                    "threshold": 0.45,
                },
                temperature=0,
                condition_on_previous_text=False,
                word_timestamps=True,
            )

            segments = list(segments_iter)
            total = len(segments)
            if total == 0:
                raise ValueError("لم يتم العثور على كلام في هذا الفيديو")

            if job.source_lang in ("auto", "", None):
                job.source_lang = info.language or "en"

            texts = []
            for i, seg in enumerate(segments):
                _check_canceled(job)
                texts.append(seg.text)
                pct = 20 + int((i + 1) / total * 45)
                _update(job, "transcribing", pct, f"التفريغ: {i + 1}/{total} مقطع", broadcast)

            if job.target_lang and job.target_lang != job.source_lang:
                _update(job, "translating", 65, "جارٍ الترجمة إلى اللغة الهدف...", broadcast)
                translated: list = [None] * total
                done = 0
                with concurrent.futures.ThreadPoolExecutor(
                    max_workers=min(8, max(1, total)),
                    thread_name_prefix="translate",
                ) as pool:
                    futures = {
                        pool.submit(
                            translate_text,
                            texts[i],
                            job.source_lang,
                            job.target_lang,
                        ): i
                        for i in range(total)
                    }
                    for fut in concurrent.futures.as_completed(futures):
                        idx = futures[fut]
                        translated[idx] = fut.result()
                        done += 1
                        _check_canceled(job)
                        pct = 65 + int(done / total * 20)
                        _update(job, "translating", pct, f"الترجمة: {done}/{total} مقطع", broadcast)
            else:
                translated = texts

            srt_path.write_text(build_srt(segments, translated), encoding="utf-8")

            _check_canceled(job)
            _update(job, "burning", 85, "جارٍ حرق الترجمة على الفيديو...", broadcast)
            burn_subtitles(
                job.input_path,
                srt_path,
                output_path,
                job.target_lang,
                cancel_event=job.cancel_event,
            )
            output_path.chmod(0o644)

            job.output_url = f"/outputs/{output_name}"
            _update(job, "done", 100, "تمت الترجمة بنجاح", broadcast)
    except JobCancelled:
        logger.info("Job %s cancelled", job.id)
        job.status = "canceled"
        job.stage_message = "أُلغيت المعالجة"
        job.finished_at = datetime.now().isoformat()
        try:
            broadcast(job)
        except Exception:
            pass
    except Exception as e:  # noqa: BLE001
        logger.exception("Job %s failed", job.id)
        job.status = "failed"
        job.error = str(e)
        job.finished_at = datetime.now().isoformat()
        try:
            broadcast(job)
        except Exception:
            pass


def _check_canceled(job: Job):
    if job.cancel_event.is_set():
        raise JobCancelled()


def _update(job: Job, status: str, progress: int, message: str, broadcast):
    job.status = status
    job.progress = progress
    job.stage_message = message
    if status in ("done", "failed"):
        job.finished_at = datetime.now().isoformat()
    try:
        broadcast(job)
    except Exception:
        pass
