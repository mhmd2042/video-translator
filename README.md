# 🎬 Video Translator — AI Subtitles & Dubbing Burner

A **fully free, high-accuracy** video translation app built with **Flutter + FastAPI**.

It extracts speech, transcribes it with **Whisper**, translates it into 50+ languages,
and **burns the subtitles directly into the video** — all locally, on your own hardware,
with no paid APIs and no data leaving your network.

> Architecture: **hybrid on-device + self-hosted server.** Speech transcription runs on
> the phone itself (whisper.cpp via `whisper_kit`), while translation and hardware-accelerated
> subtitle burning run on your own FastAPI server — no cloud dependency, no per-minute costs.

---

## ✨ Features

- 🗣️ **On-device transcription** — Whisper runs directly on the phone (base/medium models),
  no upload of audio anywhere.
- 🌍 **50+ languages** — translate subtitles with Google Translate (free) + Argos offline fallback.
- 🎞️ **GPU-accelerated burning** — ffmpeg + libass with **VAAPI** hardware encoding on the server,
  full control over font, size, outline, and shadow (clean Arabic rendering, no boxes).
- 📱 **Hybrid pipeline** — the phone transcribes locally; the server handles translation + burn.
- ⏹️ **Full job control** — cancel running jobs, delete videos, live progress via WebSocket.
- 🗂️ **Web dashboard** — a clean RTL Arabic monitoring page at the server root.
- 🔓 **100% free & self-hosted** — whisper.cpp, faster-whisper, Argos, Google Translate, ffmpeg.

---

## 🧱 Architecture

```
┌────────────────────────────┐        ┌──────────────────────────────────────┐
│        Android app         │        │          FastAPI server              │
│                            │        │                                      │
│   pick video ──────────────┼───────►│  POST /translate-batch (JSON)        │
│   extract audio (MediaCodec)│        │      → Google/Argos translation      │
│   Whisper transcription     │        │  POST /burn (video + SRT)            │
│   (whisper.cpp, on-device)  │◄───────┤      → ffmpeg + libass + VAAPI       │
│   build SRT ────────────────┼───────►│                                      │
│   download burned video     │◄───────│  POST /outputs/xxx_burned.mp4        │
└────────────────────────────┘        └──────────────────────────────────────┘
```

- **Transcription** = on-device (fast, free, private).
- **Translation** = server (batch, parallel).
- **Burning** = server with hardware acceleration (VAAPI) — but the app falls back
  gracefully to any CPU when VAAPI is unavailable.

---

## 📱 App (Flutter)

```
app/
├── lib/
│   ├── screens/home_screen.dart      # UI + hybrid processing flow
│   ├── services/api_service.dart     # REST + WebSocket client
│   ├── services/local_transcriber.dart  # on-device audio extract + Whisper
│   ├── models/video_job.dart
│   └── widgets/job_card.dart         # progress / cancel / delete
├── android/ …                        # patched NDK version (see below)
└── pubspec.yaml
```

### ⚠️ Required patches to the `whisper_kit` package

`whisper_kit 0.3.1` (third-party) ships two bugs that break on-device transcription.
Both fixes live **outside the repo** in the pub-cache; apply them after `flutter pub get`:

**1. NDK version** — the pinned NDK `28.0.13004108` is broken (missing `source.properties`).
Pin a working NDK in both Gradle files:

- `~/.pub-cache/hosted/pub.dev/whisper_kit-0.3.1/android/build.gradle.kts`
- `app/android/app/build.gradle.kts`

```kotlin
ndkVersion = "28.2.13676358"
```

**2. `language: "auto"` transcription bug** — with auto-detect enabled, `whisper_full`
returns immediately *after* language detection, before transcribing → empty segments.
Force detection + transcription in `src/main.cpp`:

```cpp
// whisper_kit-0.3.1/src/main.cpp, line ~210
- wparams.detect_language = params.language == "auto";
+ wparams.detect_language = false;
```

> A script `scripts/patch_whisper_kit.sh` applies both automatically.

---

## 🖥️ Server (FastAPI)

```
backend/
├── main.py            # REST + WebSocket API, job management
├── pipeline.py        # translation, SRT, ffmpeg burn (VAAPI / CPU)
├── dashboard.html     # RTL Arabic monitoring dashboard
└── requirements.txt
```

### Run locally

```bash
cd backend
python -m venv ../venv && ../venv/bin/pip install -r requirements.txt
../venv/bin/python main.py          # listens on 0.0.0.0:8001
```

`/translate-batch`, `/burn`, `/upload`, `/jobs`, `/ws` — full API docs at `/docs`.

---

## 📡 API overview

| Method | Endpoint                 | Purpose                                   |
|--------|--------------------------|-------------------------------------------|
| POST   | `/upload`                | full server-side pipeline (legacy)        |
| POST   | `/translate-batch`       | translate subtitle segments (parallel)    |
| POST   | `/burn`                  | burn translated SRT into a video          |
| POST   | `/jobs/{id}/cancel`      | cancel a running job                      |
| DELETE | `/jobs/{id}`             | delete job + its files                    |
| POST   | `/jobs/clear`            | wipe all jobs and files                   |
| GET    | `/ws`                    | live job updates (WebSocket)              |
| GET    | `/`                      | monitoring dashboard                      |

---

## 🚀 Deploying the server

The server is a standard FastAPI app and deploys to any container host
(HuggingFace Spaces, Render, Railway, Oracle Always-Free, …). Example Dockerfile:

```dockerfile
FROM python:3.11-slim
RUN apt-get update && apt-get install -y ffmpeg libass-dev fonts-noto-core \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY backend/ /app/
RUN pip install --no-cache-dir -r requirements.txt
EXPOSE 8001
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8001"]
```

> VAAPI hardware encoding is available only on machines with an Intel iGPU
> (e.g. a laptop). On cloud hosts the burner falls back to CPU automatically.

---

## 📸 Screenshots

<!-- add app + dashboard screenshots here -->

---

## 🛠️ Tech stack

- **Flutter** (Dart) — Android UI
- **whisper_kit** / whisper.cpp — on-device ASR
- **FastAPI + uvicorn** — backend API
- **ffmpeg + libass** — subtitle burning (VAAPI/CPU)
- **Google Translate (free) + Argos Translate** — MT engines

---

## 📄 License

MIT — free to use, study, and build on. (whisper.cpp and ffmpeg carry their own licenses.)
