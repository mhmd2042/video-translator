# STEP 6 — PHASE 0 AUDIT REPORT

**Date:** 2026-09-11
**Scope:** Full read-only audit of the Android Flutter app (`app/`) and its interaction with the Samsung S8 server (Termux). Phase 0 = AUDIT ONLY. No code was modified.
**Devices used:**
- Samsung S8 `ce041714489da4b40c` (production server, Termux)
- Xiaomi 23090RA98G `95NJ55C68TTSHEIJ` (tester, app v1.2.0 / code 3, installed 2026-08-25)

---

## Overall Verdict

**Conditional PASS — the app is functional end-to-end at the server level and launches/connects correctly on a real device, but ONE CRITICAL on-device bug blocks the core job-management experience, and ONE HIGH boot-script inconsistency threatens server availability after a phone reboot.** The app is not feature-polish-ready until the Critical is fixed and re-validated on-device.

Everything below was verified by direct code reading, by live server API checks, and by on-device behavior (UI hierarchy dumps + server request logs). No assumption was left unchecked where the hardware permitted.

---

## Section-by-Section Results

### 1. Server Setup (S8) — PASS (1 Medium note)
- S8 serves `s8_server.py` on `127.0.0.1:8001` behind a Cloudflare **Quick Tunnel** (mode=`quick`, confirmed in `tunnel_mode.txt`).
- Verified live: `/health` 200, `/languages` returns 51 languages, `/tunnel-url` returns the same URL as the running tunnel (self-consistent).
- Mutations and sensitive GETs enforce auth (`X-Auth-Token` header; query-token rejected for GETs). Verified 401s earlier and confirmed 200s with header.
- All infra processes running as single instances (see §12).
- **Medium:** the boot-time start script does not use the tunnel watchdog (see §12 → High); this does not affect an already-running stack.

### 2. Video Workflow — PASS (server chain) / ISSUE (phone job visibility)
- Server chain verified end-to-end: `/translate-batch` (EN/FR/JA→AR), `/burn` (multipart `file` + inline `srt` field + `target_lang`/`source_lang`), MP4 output download, 2-job queue concurrency, cancel, delete.
- Phone side implements: local audio extraction (`extractAudioWav` via Android `MediaCodec`, `MainActivity.kt`), Whisper transcription (`whisper_kit`), diarization, SRT build, then server translate + burn (`home_screen.dart` `_processLocally`).
- The phone relays its LAN IPs to the server (`/set-relay`) so the S8 can reach Google/DeepL/Bing/MyMemory through the phone's network when its own rate-limit triggers — confirmed the registration loop runs on-device (server log shows `/set-relay` every ~10 s).
- **CRITICAL:** server-created video jobs never appear on the phone's "فيديوهاتي" list (root cause in §5/§9).

### 3. Novel — PASS (server chain + UI)
- `/translate-novel` (txt/epub), job queue, conversion, and output download verified server-side. `DocScreen` supports multiple files, mode selector (رواية), language pickers, jobs list with live progress, download and delete.
- Because `DocScreen` constructs its **own** `ApiService` and **awaits** `init()` before its first fetch, plus polls every 2 s, doc jobs load correctly even with the quick-tunnel SSE quirk (contrasts with §5).
- On-device novel kick-off was not repeatable in this session only because touch injection is blocked on this device (see §9); the code path and server path both verified independently.

### 4. Manga/Manhwa — PASS (server chain + UI)
- `/translate-manga` (png/jpg/jpeg/webp/bmp/zip) with an OCR-language allow-list, page counting, and zipped photo output verified server-side. Noted in UI hint text (يابانية، كورية، صينية).
- Same `DocScreen` polling benefits as §3. Remote kick-off limited by input-injection restriction (same as §9).

### 5. Job Management — ISSUE (CRITICAL)
- Cancel: local jobs use a client-side flag (`_cancelRequests`), server jobs call `POST /jobs/{id}/cancel`; UI shows `canceling → canceled`. Verified server-side.
- Delete: `DELETE /jobs/{id}`, plus swipe-to-dismiss with confirm dialog; active jobs are protected from deletion (`home_screen.dart:629`). Doc delete via `/doc-delete` with same confirm guard.
- **CRITICAL — the phone video job list never synchronizes:**
  - `providers.dart:11-16` creates `ApiService()` and calls `svc.init()` WITHOUT awaiting it.
  - `VideoJobsNotifier._init()` (`providers.dart:81-84`) then immediately calls `loadJobs()` → `fetchJobs()`. On a cold start this runs while `baseUrl` is still `''` (SP not yet loaded), so the fetch throws before any request is made; the `catch (_) {}` silently leaves an empty list with `loading=false`.
  - `languagesProvider` suffers the same race → falls back to the 13-language hardcoded list, silently.
  - The provider wires **only SSE** (`api.connect(...)`, `providers.dart:83`). The polling fallback that exists in the API layer (`ApiService.connectPoll`, `api_service.dart:454`) is never connected. Quick Tunnel buffers SSE, so even when the event stream "works" the device gets no timely job updates.
  - **Server log proof (this audit):** after several fresh app starts, the only requests the phone ever made were `GET /health`, `POST /set-relay`, `GET /events`. It never issued `GET /jobs` or `GET /languages`. A burn job created on the S8 (`done`, verified) never appeared on the phone, before or after an app restart.
  - Net effect: "فيديوهاتي" is permanently empty on-device, server jobs are invisible, and cancel/delete of server jobs are unreachable from the phone UI.
  - Contrast: `DocScreen._init()` (`doc_screen.dart:58-62`) **awaits** `_api.init()` before any fetch and polls every 2 s — this is the correct pattern and explains why doc jobs work.

### 6. Error UX — ISSUE (Medium)
- Connection problems are surfaced well: cloud icon + tooltips (متصل بالخادم / غير متصل — اضغط لتغيير العنوان / خطأ في الاتصال), a server-address dialog with live "اختبار" and error text, offline/error states, `SocketException`/timeout handling.
- **Data-load errors are silent:** every list fetch (`loadJobs`, `fetchDocJobs`, `languagesProvider`, `doc_screen.dart _refresh`) swallows exceptions and renders "لا توجد ... بعد" (empty state) with no error message, retry button, or distinction between "server empty" and "fetch failed". A user cannot tell the difference.
- Job-card failure path renders `job.error` when available (good). Upload/submit/download use SnackBars with Arabic text (good).

### 7. UI / Design — PASS
- Cohesive dark theme (`theme.dart`), consistent spacing/radius tokens, segmented Fast/Pro toggle, progress bars with stage messages, status badges/icons, empty states, delete/cancel affordances with confirm dialogs. No blocking layout issues observed on the 1220×2712 test screen.

### 8. RTL / Arabic–English — PASS (1 Minor note)
- `MaterialApp` locale `ar`, `supportedLocales` `[ar, en]`, all three localization delegates present (`main.dart:23-29`).
- All user-facing strings are Arabic and render correctly on-device (verified via UI dump).
- Explicit `TextDirection.rtl` on the doc delete dialog (good), URL fields forced LTR (good).
- **Minor:** strings are hardcoded (no `arb`/intl layer); acceptable for current scope, noted for maintainability.

### 9. Real Device Regression — ISSUE (CRITICAL reproduced on hardware)
- Xiaomi SP updated to the current live URL, force-stop + relaunch: home screen draws fully (+2.2 s), shows **متصل بالخادم** (connected), language pickers, Fast/Pro, empty list, Add-video button.
- Server logs during that session (see §5) prove the requests above — i.e., the CRITICAL was reproduced live on the phone, not just reasoned from code.
- A video burn job created via the API (2 s clip → `done`, MP4 available at `/outputs/...`) never appeared on the device. Deleted after test (server state clean: 0 jobs).
- S8 side verified healthy; `/jobs` returns correct data when called with the proper header (laptop curl, 200).
- **Constraints encountered (documented):** `adb shell input tap` is blocked by `SecurityException` (no INJECT_EVENTS) on this Xiaomi, so interaction is verifiable only via `uiautomator dump` screens; the external cross-network test remains PENDING (no second network available).

### 10. Code / Architecture — ISSUE (Medium)
- Small, readable Riverpod + 2-screen architecture. No provider leaks on dispose; `disconnect()` properly closes SSE/poll timers.
- **Medium — duplicate API singletons:** `DocScreen` constructs a second `ApiService()` (`doc_screen.dart:26`) with its own init/health timer/SSE client, separate from the provider singleton. Risk: URL changes made via the home-screen dialog are not seen by the doc screen until it re-inits, and two health-poll timers run concurrently.
- **Medium — static auth token embedded in source** (`api_service.dart:29`): the same token is compiled into the app binary and lives in the repo; rotating it requires an app re-release. (Value deliberately not reproduced in this report.)
- Dead/duplicated code: `ApiService.uploadVideos` is unused (the upload flow is local-first), `connectPoll` exists but is never wired (directly related to the CRITICAL), `downloadVideo` unused.
- Minor: `version: 1.2.0+3` was never bumped per change; installed APK (2026-08-25) is current-version but younger than some code changes.
- Protected files were reviewed read-only exactly as instructed.

### 11. Build / Static Analysis — PASS (analysis) / ISSUE (1 stale test, Minor)
- `dart analyze` → **No issues found!**
- `flutter build apk --debug` → **✓ Built** `build/app/outputs/flutter-apk/app-debug.apk` (~107 s).
- `flutter test` → **1 of 2 tests FAIL:** `test/widget_test.dart:14` asserts `AppColors.bg == 0xFF0F0F1E` and `AppColors.primary == 0xFF7C4DFF`, but `theme.dart` defines `bg = 0xFF09090D` and `primary = 0xFF1E88E5`. The test file is stale relative to the theme.

### 12. Step 5 Infrastructure Safety — PASS (currently healthy) / ISSUE (High — boot wiring)
- At audit start the entire S8 stack was DOWN (~16 h since last activity; no server, no tunnel, no watchdogs). The documented recovery (`./start_server.sh`) restored it; no code change. Reason for the earlier lengthy outage is explained below.
- Current live state: **1** `s8_server.py`, **1** `watchdog.sh`, **1** `tunnel_watchdog.sh`, **1** `control_server.py`, **1** `cloudflared` (no duplicates/leaks). Tunnel mode `quick`. URL captured correctly (`tunnel_url.txt` matches `/tunnel-url` and the live host).
- The earlier tunnel-bug fix (env-var `TUNNEL_NAME` leaking into cloudflared) remains in place and verified: with the var set the quick tunnel fails on the origin-cert path; with it cleared it launches cleanly. This is why the stack must NOT be reverted to the old script.
- **HIGH — boot script inconsistency:** `.termux/boot/start_server.sh` line 19 launches **`bash tunnel.sh start`** (the old 690-byte plain quick-tunnel script: no watchdog, no URL capture to `tunnel_url.txt`). The manual `./start_server.sh` correctly uses `tunnel_watchdog.sh`. Consequence: after any phone reboot the tunnel runs "dumb" (no capture, no recovery), which is the most plausible cause of the stack being down for ~16 h. Boot-triggered restarts are not equivalent to manual restarts.

---

## Issue Summary

**Critical (1)**
- C1 — Phone video job list never syncs: unawaited `ApiService.init()` + no wired polling fallback → `GET /jobs`/`/languages` never fire on-device; list stays permanently empty and server-cancel/delete unreachable. Files: `providers.dart:13-15,81-84`, `api_service.dart:378-409` (SSE only) / `:454` (poll unused). Verified on Xiaomi + S8 logs.

**High (1)**
- H1 — Boot script runs old `tunnel.sh` instead of `tunnel_watchdog.sh` (`.termux/boot/start_server.sh:19`) → post-reboot tunnel has no watchdog/URL capture; caused the ~16 h stack-down observed at audit start.

**Medium (4)**
- M1 — Duplicate `ApiService` instance in `DocScreen` (`doc_screen.dart:26`) → divergent URL/timers/SSE.
- M2 — Static auth token compiled into the app binary + repo (`api_service.dart:29`).
- M3 — Silent data-load failures render as "no jobs/empty" with no error/retry (sections 5,6).
- M4 — (folder under M-range) — same race hits `languagesProvider` → silently degrades to the 13-language fallback.

**Minor (4)**
- m1 — Stale `flutter test` color assertions (`test/widget_test.dart:14`).
- m2 — Dead code: `uploadVideos`, `connectPoll`, `downloadVideo`.
- m3 — Hardcoded strings (no intl layer).
- m4 — App version not bumped per change; installed APK predates some code changes.

**Pending / not testable**
- External (cross-network) verification — no second network available.
- On-device file-pick-through-UI flows — blocked by input-injection restriction on the Xiaomi.

---

## Recommended Implementation Order
1. **Fix C1** (allowed files: `providers.dart`, `api_service.dart` — NOT on the protected list): make `apiServiceProvider` resolve only after `init()` completes (or expose an awaited baseUrl latch), and wire `connectPoll` as fallback so the video list loads and updates with or without SSE. Single change, highest impact.
2. **Fix H1** on S8: align `.termux/boot/start_server.sh` to launch `tunnel_watchdog.sh` (same as manual `start_server.sh`). Keep the `TUNNEL_NAME`/`TUNNEL_HOSTNAME` cleanup.
3. Add a retry/error state for list fetches so "empty" ≠ "failed" (M3) and use one shared `ApiService` (M1).
4. Move the auth token out of the app binary (build-time config) (M2).
5. Update the stale widget test + bump the app version (m1, m4); remove dead API methods (m2).
6. Re-run on-device regression including the external-network test when a second network is available.

---

**No files modified — audit only.**

## Final Recommendation
Proceed to **Phase 1 focused on C1 first**: it is small, isolated, and unlocks the core "see your jobs / download your video" flow on the phone, which is the heart of the app. Validate immediately with a burn job pushed through the API while the phone is open, then re-run the §9 device regression. Everything else can follow the ordering above; server-level capabilities are already solid.