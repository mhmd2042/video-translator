import asyncio
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from fastapi import FastAPI, File, Form, Request, UploadFile, WebSocket, WebSocketDisconnect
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
executor = ThreadPoolExecutor(max_workers=MAX_CONCURRENT)

jobs: dict[str, Job] = {}
jobs_lock = asyncio.Lock()

connected: set[WebSocket] = set()


# ---------------------------------------------------------------------------
# WebSocket broadcast
# ---------------------------------------------------------------------------

async def broadcast(job: Job):
    if not connected:
        return
    data = job.to_dict()
    dead = []
    for ws in connected:
        try:
            await ws.send_json({"type": "job_update", "job": data})
        except Exception:
            dead.append(ws)
    for ws in dead:
        connected.discard(ws)


def notify_sync(job: Job):
    """Called from worker threads -> schedules broadcast on the event loop."""
    try:
        loop = asyncio.get_event_loop()
        if loop.is_running():
            asyncio.run_coroutine_threadsafe(broadcast(job), loop)
        else:
            loop.run_until_complete(broadcast(job))
    except RuntimeError:
        # no event loop in this thread: fire and forget
        asyncio.run(broadcast(job))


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
        executor.submit(process_job, job, notify_sync)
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
    form = await request.form()
    target_lang = str(form.get("target_lang") or "")
    srt_text = str(form.get("srt") or "")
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


@app.websocket("/ws")
async def ws_endpoint(ws: WebSocket):
    await ws.accept()
    connected.add(ws)
    try:
        # send current state snapshot on connect
        async with jobs_lock:
            snapshot = [j.to_dict() for j in jobs.values()]
        await ws.send_json({"type": "snapshot", "jobs": snapshot})
        while True:
            msg = await ws.receive_text()
            # keep-alive: ignore ping messages
            if msg == "ping":
                await ws.send_text("pong")
    except WebSocketDisconnect:
        pass
    finally:
        connected.discard(ws)


if __name__ == "__main__":
    import os

    import uvicorn

    port = int(os.environ.get("PORT", "8001"))
    uvicorn.run(app, host="0.0.0.0", port=port)
