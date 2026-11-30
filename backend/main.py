# DEPRECATED - do not run or deploy this server.
# The canonical server is s8/s8_server.py on the Termux phone (Galaxy S8+),
# reached only over Tailscale for personal trial use. This backend/ FastAPI
# server has NO authentication at all (see analysis REPORT.md, C1) and is
# kept for reference only. If it is ever revived, add the same X-Auth-Token
# check used by s8_server.py to every route first.
import asyncio
import subprocess
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from fastapi import FastAPI, File, Form, Request, UploadFile
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse

from pipeline import (
    OUTPUTS_DIR,
    UPLOADS_DIR,
    Job,
    burn_subtitles,
    process_job,
    translate_text,
)

app = FastAPI(title="Video Translator API", version="1.0.0")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

MAX_CONCURRENT = int(__import__("os").environ.get("MAX_CONCURRENT", "2"))

# C5: upload size limits - 500 MB for video, 10 MB for JSON/text bodies.
# Requests whose declared Content-Length exceeds the limit are rejected
# with 413 before the body is read into memory.
MAX_VIDEO_UPLOAD_BYTES = 500 * 1024 * 1024
MAX_TEXT_BODY_BYTES = 10 * 1024 * 1024


def _content_length_over(request: Request, limit: int) -> bool:
    """True when the declared Content-Length exceeds `limit`."""
    try:
        return int(request.headers.get("content-length") or 0) > limit
    except ValueError:
        return False
executor = ThreadPoolExecutor(max_workers=MAX_CONCURRENT)

jobs: dict[str, Job] = {}
jobs_lock = asyncio.Lock()


def _noop(_job: Job):
    """Progress is read via polling on /jobs; no push channel needed."""
    pass


# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

LANGUAGES = {
    "ar": "العربية",
    "en": "English",
    "fr": "Français",
    "es": "Español",
    "de": "Deutsch",
    "pt": "Português",
    "ru": "Русский",
    "tr": "Türkçe",
    "it": "Italiano",
    "nl": "Nederlands",
    "ja": "日本語",
    "ko": "한국어",
    "zh": "中文",
    "hi": "हिन्दी",
    "ur": "اردو",
    "fa": "فارسی",
    "id": "Bahasa Indonesia",
    "vi": "Tiếng Việt",
    "th": "ไทย",
    "pl": "Polski",
    "uk": "Українська",
    "he": "עברית",
    "el": "Ελληνικά",
    "sv": "Svenska",
    "da": "Dansk",
    "no": "Norsk",
    "fi": "Suomi",
    "cs": "Čeština",
    "ro": "Română",
    "hu": "Magyar",
    "bg": "Български",
    "az": "Azərbaycanca",
    "kk": "Қазақша",
    "ta": "தமிழ்",
    "bn": "বাংলা",
    "ms": "Bahasa Melayu",
    "tl": "Filipino",
    "is": "Íslenska",
    "sq": "Shqip",
    "lv": "Latviešu",
    "lt": "Lietuvių",
    "et": "Eesti",
    "ka": "ქართული",
    "be": "Беларуская",
    "sr": "Српски",
    "sk": "Slovenčina",
    "hr": "Hrvatski",
    "sl": "Slovenščina",
    "hy": "Հայերեն",
    "mk": "Македонски",
    "mn": "Монгол",
}


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/", response_class=HTMLResponse)
def root():
    return HTMLResponse(Path(__file__).parent.joinpath("dashboard.html").read_text(encoding="utf-8"))


@app.get("/languages")
def languages():
    return LANGUAGES


@app.get("/jobs")
async def list_jobs():
    async with jobs_lock:
        return [j.to_dict() for j in jobs.values()]


@app.get("/jobs/{job_id}")
async def get_job(job_id: str):
    async with jobs_lock:
        job = jobs.get(job_id)
    if not job:
        return {"error": "not found"}
    return job.to_dict()


@app.post("/upload")
async def upload(request: Request):
    if _content_length_over(request, MAX_VIDEO_UPLOAD_BYTES):
        return JSONResponse(status_code=413, content={"error": "request too large", "limit_bytes": MAX_VIDEO_UPLOAD_BYTES})
    form = await request.form()
    source_lang = str(form.get("source_lang") or "auto")
    target_lang = str(form.get("target_lang") or "")
    quality = str(form.get("quality") or "fast")
    files = form.getlist("files") or form.getlist("file")
    if not files:
        return JSONResponse(
            status_code=400,
            content={"error": "no files provided"},
        )

    created = []
    for file in files:
        job_id = uuid.uuid4().hex[:12]
        ext = Path(file.filename).suffix or ".mp4"
        dest = UPLOADS_DIR / f"{job_id}{ext}"
        content = await file.read()
        dest.write_bytes(content)

        job = Job(
            id=job_id,
            filename=file.filename,
            source_lang=source_lang,
            target_lang=target_lang,
            quality=quality,
            input_path=dest,
        )
        async with jobs_lock:
            jobs[job_id] = job

        # start processing in the parallel executor
        executor.submit(process_job, job, _noop)
        created.append(job.to_dict())

    return {"jobs": created}


@app.get("/outputs/{filename}")
def get_output(filename: str):
    path = OUTPUTS_DIR / filename
    if not path.exists():
        return {"error": "file not found"}
    return FileResponse(path, media_type="video/mp4", filename=filename)


@app.post("/burn")
async def burn(request: Request):
    """Burn an already-translated SRT into a video (used by the on-device flow)."""
    if _content_length_over(request, MAX_VIDEO_UPLOAD_BYTES):
        return JSONResponse(status_code=413, content={"error": "request too large", "limit_bytes": MAX_VIDEO_UPLOAD_BYTES})
    form = await request.form()
    target_lang = str(form.get("target_lang") or "")
    raw_srt = form.get("srt") or ""
    if hasattr(raw_srt, "read"):
        srt_text = (await raw_srt.read()).decode("utf-8", errors="replace")
    else:
        srt_text = str(raw_srt)
    files = form.getlist("files") or form.getlist("file")
    if not files:
        return JSONResponse(
            status_code=400,
            content={"error": "no files provided"},
        )
    if not srt_text.strip():
        return JSONResponse(
            status_code=400,
            content={"error": "no srt provided"},
        )

    file = files[0]
    job_id = uuid.uuid4().hex[:12]
    ext = Path(file.filename).suffix or ".mp4"
    video_path = UPLOADS_DIR / f"{job_id}{ext}"
    srt_path = UPLOADS_DIR / f"{job_id}.srt"
    video_path.write_bytes(await file.read())
    srt_path.write_text(srt_text, encoding="utf-8")

    output_name = f"{job_id}_burned.mp4"
    output_path = OUTPUTS_DIR / output_name

    def _do_burn():
        burn_subtitles(video_path, srt_path, output_path, target_lang)
        output_path.chmod(0o644)

    try:
        await asyncio.to_thread(_do_burn)
    except subprocess.CalledProcessError as e:
        return JSONResponse(
            status_code=500,
            content={
                "error": str(e),
                "stderr": e.stderr[-2000:] if e.stderr else None,
            },
        )
    except Exception as e:  # noqa: BLE001
        return JSONResponse(status_code=500, content={"error": str(e)})

    return {"url": f"/outputs/{output_name}"}


@app.delete("/jobs/{job_id}")
async def delete_job(job_id: str):
    async with jobs_lock:
        job = jobs.pop(job_id, None)
    if not job:
        return {"error": "not found"}
    # delete the input and output files
    for f in list(UPLOADS_DIR.iterdir()) + list(OUTPUTS_DIR.iterdir()):
        if f.stem == job_id or f.name.startswith(job_id):
            try:
                f.unlink(missing_ok=True)
            except OSError:
                pass
    return {"deleted": job_id}


@app.post("/jobs/{job_id}/cancel")
async def cancel_job(job_id: str):
    async with jobs_lock:
        job = jobs.get(job_id)
    if not job:
        return {"error": "not found"}
    job.cancel_event.set()
    job.status = "canceling"
    job.stage_message = "جارٍ إيقاف المعالجة..."
    return {"ok": True}


@app.post("/jobs/clear")
async def clear_jobs():
    async with jobs_lock:
        for job in jobs.values():
            job.cancel_event.set()
        jobs.clear()
    # delete every uploaded / generated file
    for d in (UPLOADS_DIR, OUTPUTS_DIR):
        for f in d.iterdir():
            try:
                f.unlink(missing_ok=True)
            except OSError:
                pass
    return {"ok": True, "cleared": True}


@app.post("/test-translate")
def test_translate(source_lang: str = Form("en"), target_lang: str = Form("ar")):
    try:
        result = translate_text("Hello, welcome to the video translator app.", source_lang, target_lang)
        return {"ok": True, "result": result}
    except Exception as e:  # noqa: BLE001
        return {"ok": False, "error": str(e)}


@app.post("/translate-batch")
async def translate_batch(request: Request):
    """Translate a batch of subtitle segments (used by the on-device flow)."""
    if _content_length_over(request, MAX_TEXT_BODY_BYTES):
        return JSONResponse(status_code=413, content={"error": "request too large", "limit_bytes": MAX_TEXT_BODY_BYTES})
    try:
        body = await request.json()
    except Exception:  # noqa: BLE001
        return JSONResponse(status_code=400, content={"error": "invalid json"})

    source_lang = str(body.get("source_lang") or "auto")
    target_lang = str(body.get("target_lang") or "ar")
    segments = body.get("segments") or []
    if not isinstance(segments, list) or not segments:
        return JSONResponse(status_code=400, content={"error": "no segments"})

    def _worker(item):
        text = str(item.get("text") or "").strip()
        if not text:
            return {"id": item.get("id"), "text": ""}
        return {
            "id": item.get("id"),
            "text": translate_text(text, source_lang, target_lang),
        }

    try:
        results = await asyncio.to_thread(
            lambda: list(executor.map(_worker, segments, chunksize=1))
        )
    except Exception as e:  # noqa: BLE001
        return JSONResponse(status_code=500, content={"error": str(e)})

    return {"translations": results}


if __name__ == "__main__":
    import os

    import uvicorn

    port = int(os.environ.get("PORT", "8001"))
    uvicorn.run(app, host="0.0.0.0", port=port)
