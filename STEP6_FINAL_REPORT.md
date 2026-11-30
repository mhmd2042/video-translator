# STEP 6 — PHASE 1 IMPLEMENTATION REPORT

**Date:** 2026-09-12
**Scope:** Fix the CRITICAL Android startup initialization race, the HIGH S8 boot-recovery wiring, medium data-loading error handling, the DocScreen duplicate ApiService, and the stale widget test — with deterministic init, smallest safe changes, S8-only Quick Tunnel, and an on-device proof that the app actually sends `GET /jobs` and `GET /languages` after cold start.
**Predecessor:** `STEP6_PHASE0_AUDIT_REPORT.md` (audit; no files modified).

---

## Overall Verdict

**PASS for all in-scope items, with documented exclusions.**

- The CRITICAL startup race is fixed and **proven on hardware** (S8 server `server.log` shows the device sending `GET /health → GET /languages → GET /jobs → GET /events` at every cold start, then polling `GET /jobs` every 2 s).
- The S8 boot chain now launches the **current** watchdog + tunnel-watchdog stack (not the legacy `tunnel.sh`), and a single-boot execution yields exactly **one** watchdog and **one** cloudflared with a captured URL.
- Static analysis clean, all 2 unit tests pass, debug APK builds, and the Android app was regression-tested over three Quick-Tunnel URL rotations.
- Auth token is never exposed in this report, source, logs, or screenshots.
- **Not done / pending (honest):** external cross-network test, true S8 power-cycle (validated instead by executing the boot entrypoint), on-device UI-tap flows (device blocks input injection).

---

## 1. Startup Initialization Fix

**Status: PASS — root cause removed, race eliminated deterministically (no timers/delays to hide it).**

- `ApiService` now performs a **single idempotent initialization**: `init()` runs `_initialize()` exactly once behind a `_initFuture`, and `ensureInitialized()` awaits that one future. Providers can no longer race ahead of URL loading.
- `connectionProvider`, `languagesProvider`, and `VideoJobsNotifier` all `await ensureInitialized()` before the first request, so every dependent provider deterministically waits for URL load + health check.
- No `Future.delayed`, `sleep`, or retry loops introduced. The 2 s `/jobs` polling is the **existing** fallback used by the app and server, not a race-masking mechanism.
- Contract preserved: SharedPreferences key `flutter.server_base_url`, `X-Auth-Token` mechanism, connection stream, health polling, reconnect, and all endpoints unchanged.

## 2. Initial Video Job Synchronization

**Status: PASS.**

- After init completes, `fetchJobs()` runs immediately and the list is rendered from the server response (loading, empty, or populated paths all deterministic).
- First load failure is now **visible**: the state carries an `error` and the UI shows a dedicated error card with an تأكيد `إعادة المحاولة` (retry) button (see §7); success clears it. Previously failure was silent and indistinguishable from "empty".
- Verified on device: every cold start produces `GET /jobs` 200, and `GET /jobs` keeps polling at ~2 s so jobs created server-side appear while the app is open.

## 3. Language Synchronization

**Status: PASS.**

- `languagesProvider` awaits `ensureInitialized()` before `fetchLanguages()`, so it no longer falls into the 13-language fallback simply because it ran too early.
- Fallback still exists **only for a real fetch failure** (server unreachable/parse error) — unchanged behavior, now correct.
- On offline→connected transitions (reconnect or automatic recovery) `languagesProvider` is invalidated and refetches.
- Verified on device: `GET /languages` 200 appears in the startup sequence on every cold start, including after three tunnel-URL rotations.

## 4. Connection + Data Sync Deterministic Flow

**Status: PASS.**

Actual on-device order observed in `server.log` after a cold start:
`POST /set-relay → GET /health → GET /languages → GET /jobs → GET /events (SSE) → GET /jobs (2 s polling)…`

- `connectionProvider` yields the current status then follows `connectionStream`.
- `VideoJobsNotifier` listens to `connectionStream`; on an offline→connected transition it reloads `/jobs` and re-subscribes `/events`, so the list self-heals after a server/network blip (proved by killing `s8_server.py`: watchdog restarted it and the phone resumed `/health` + `/jobs` within seconds).
- If the server is unavailable the app shows the normal disconnected state (no endless request spam; health polling only resumes meaningfully once reachable). SSE buffering by the Quick Tunnel is accepted as-is; the polling fallback remains fully intact.
- No new features, no UI redesign.

## 5. S8 Boot Recovery Wiring

**Status: PASS (deployed and executed).**

- Root cause (Phase-0 H1): `.termux/boot/start_server.sh` launched the legacy `bash tunnel.sh start` (no watchdog, no URL capture), lacked the `FFMPEG_PATH`/`FONTS_DIR` exports, lacked `termux-wake-lock`, and its pkill list omitted `tunnel_watchdog.sh`.
- Fix: the boot script now mirrors the manual chain exactly — exports PATH/`FFMPEG_PATH`/`FONTS_DIR`, takes `termux-wake-lock`, pkills the whole stack (including `tunnel_watchdog.sh`), then launches `s8_server.py` + `watchdog.sh` + `tunnel_watchdog.sh` + `control_server.py`, each via `setsid nohup … >> <log> 2>&1 < /dev/null &`, and appends a boot.log line with the launched PID.
- **Kill-order hardening added:** `tunnel_watchdog` holds `cloudflared` as a foreground child and bash defers SIGTERM until that child exits, so the script kills `cloudflared tunnel` **before** the watcher shells (plus a 1 s sweep) to guarantee a clean single watcher even when a stale instance is present.
- Legacy `tunnel.sh` is **not deleted** (per instructions); it simply is no longer referenced, and this report documents that it is superseded.
- Deployed to `/data/data/com.termux/files/home/.termux/boot/start_server.sh` and verified **byte-identical** (`diff` clean) against the reference on the laptop.

## 6. Boot / Self-Heal Verification

**Status: PASS.**

Executing the boot entrypoint end-to-end (device-side, via `run-as com.termux`, which is what Termux:Boot does):

- First boot run exposed a duplicate-watcher defect (two `tunnel_watchdog` + two `cloudflared`) — root-caused to the SIGTERM-deferral above, fixed with the cloudflared-first kill order, then:
- Clean teardown → **single boot run** produced exactly the intended topology:
  - processbuilder: `s8_server` (PPID 1), `watchdog.sh`, `tunnel_watchdog.sh`, `control_server.py` (all PPID 1), and **one** `cloudflared` whose PPID is the `tunnel_watchdog`.
  - Port `8001` LISTENING; `tunnel_mode.txt=quick`; `tunnel_url.txt` written with the live URL.
- **Self-heal test:** `kill -9` the cloudflared → the same watcher respawned a **single** new cloudflared with a **new** URL in ~35 s; `tunnel_url.txt` updated; no duplicate processes.
- Endpoints on the new URL: `/health` 200, `/tunnel-url` correct, `/jobs` with `X-Auth-Token` → 200, `/jobs` without auth → 401, `/languages` → 51 languages, `/doc-jobs` → 200, `/doc-outputs/` without auth → 401.

## 7. Error Handling

**Status: PASS.**

- `VideoJobsState` gained a string `error` carried through `copyWith` (with a clear-sentinel so callers can explicitly reset it).
- First-load failure surfaces a visible Arabic error card: icon `cloud_off`, message `تعذر تحميل قائمة المهام`, and an `إعادة المحاولة` button that calls `refresh()` and invalidates `languagesProvider`. No stack traces are shown. Success clears the error.
- Server unavailable still produces a normal offline UI (nodisplay of stack traces). All other pre-existing error surfaces (upload failures, download errors, doc uploads) are unchanged in this phase.

## 8. DocScreen

**Status: PASS (code), UI-tap flow NOT testable on-device (device blocks input injection).**

- Removed the duplicate `final ApiService _api = ApiService();` singleton; `_DocScreenState` is now a `ConsumerState` that reads the centrally-managed provider (`ref.read(apiServiceProvider)`), and `_init()` awaits `ensureInitialized()` — so the doc screen can no longer initialize a second service or race ahead of URL loading.
- Behavior otherwise unchanged (novel/manga modes, OCR langs, its 2 s refresh poll, cards).
- API path regression: `/translate-novel`, `/translate-manga`, `/doc-jobs` verified working over the live tunnel URL. On-device DocScreen taps are pending (see "Not Tested").

## 9. Auth Review

**Status: AUDIT-ONLY; no secrets touched.**

- The existing static token remains a compile-time constant (`api_service.dart`). This report does **not** reproduce it, and none was printed in device logs or this report.
- Verified server-side auth posture on the live tunnel: sensitive GETs (`/jobs`, `/languages`, `/doc-jobs`) require the `X-Auth-Token` header (no header → 401); mutations honor header-or-query per the existing contract; `/doc-outputs/` returns 401 without auth.
- **Follow-up (out of scope, server file is protected):** move the token out of source into user configuration (e.g., per-device secret in SharedPreferences with a settings UI), and drop query-token support so the token never transits URLs. Both are cleanly classifiable as PHASE-2 tasks.

## 10. Stale Widget Test

**Status: FIXED (trivial + unrelated to production).**

- `test/widget_test.dart:14` asserted dead theme constants (`bg 0xFF0F0F1E`, `primary 0xFF7C4DFF`). Updated to the app's actual current palette (`bg 0xFF09090D`, `primary 0xFF1E88E5`). Only the test changed; no production code touched.

## 11. Static Analysis / Build / Tests

**Status: PASS.**

- `dart analyze` → `No issues found!`
- `flutter test` → `All tests passed!` (2/2).
- `flutter build apk --debug` → `✓ Built … app-debug.apk`.
- (Tooling note: used the absolute Flutter path; `/tmp/vt_app` symlink used because the repo path is non-ASCII.)

## 12. Real-Device Regression

**Status: PASS (Android Xiaomi ↔ S8 server), with documented UI-tap exclusions.**

New debug APK installed (`adb install -r`, preserving SharedPreferences). Against the S8 Quick Tunnel:

- **Cold start:** `POST /set-relay → GET /health → GET /languages → GET /jobs → GET /events` then continuous `/jobs` polling. This is the mandatory Part-13-proof: the device genuinely issues the data requests now (previously it never did).
- **Restart:** same deterministic sequence reproduced on a second cold start.
- **Server outage recovery:** `kill -9` of `s8_server.py` → watchdog restart → device resumed `/health` + `/jobs` within a few seconds (recovery-on-reconnect path).
- **Burn pipeline:** server-side `/burn` (multipart `.mp4` + `.srt`) → `burning` → `done` in ~12 s → DELETE 200; jobs list empty afterward.
- **Tunnel rotation ×3:** URL rotated (three different trycloudflare hostnames during the session); after each rotation the SharedPreferences `flutter.server_base_url` was updated via the standard mechanism and a cold start again pulled `/languages` + `/jobs` and re-opened `/events`. The app tolerates rotation by design (reads URL at startup).
- **Cannot tap/type on the Xiaomi** (INJECT_EVENTS blocked, screen stays locked/Dozying), so job create/cancel/delete, popups, and DocScreen/manga screens were verified at the **API + requested-endpoint level** rather than visually. Screen-content dumps were unusable while sleep-locked; visual assertion of rendered list/empty state relies on the unchanged rendering path validated in Phase 0.

## 13. Regression Check

**Status: PASS — protected subsystems untouched.**

- Protected files untouched: `video_job.dart`, `doc_job.dart`, `local_transcriber.dart`, `relay_server.dart` (verified unchanged).
- Translation cascade, FFmpeg burn, OCR, manga rendering, novel logic, job API, auth contract, Quick Tunnel + watchdogs, SSE, polling fallback, S8-only topology — all intact per §6 and §12 results.
- No new dependencies, no new config, no domain/Named Tunnel/localhost/emulator/LAN fallback introduced.

---

## Files Modified

App (working tree; no commit made — per instruction, nothing committed):
- `app/lib/services/api_service.dart` — idempotent `init()` + `ensureInitialized()`; `fetchJobs/fetchLanguages/fetchDocJobs` await init. (Prior uncommitted edits present in tree; Phase-1 deltas applied on top.)
- `app/lib/providers/providers.dart` — providers await `ensureInitialized`; `VideoJobsState.error` (+clear sentinel); `VideoJobsNotifier` wires connectPoll + SSE + connection-stream recovery and surfaces errors; removed dead `_pollTimer`.
- `app/lib/screens/home_screen.dart` — jobs error UI + `إعادة المحاولة`; languages invalidation on reconnect and on connection recovery.
- `app/lib/screens/doc_screen.dart` — `ConsumerState`, central `ApiService` via provider, `ensureInitialized` in `_init`.
- `app/test/widget_test.dart` — corrected stale theme color assertions.
- (Note: `server_config.dart`, `main.dart`, `home_screen.dart` carried pre-existing uncommitted work from earlier phases; only additive Phase-1 changes were made this session.)

Device (S8, not in git):
- `.termux/boot/start_server.sh` — rewritten (see §5); reference copy on laptop: `/tmp/step6/boot_start_server_new.sh` (byte-identical on device).

Artifacts:
- `STEP6_PHASE0_AUDIT_REPORT.md` (prior deliverable), this report, `part19_home.png` (Phase-0 screenshot), `/tmp/step9_tiny.mp4`, `/tmp/step9.srt` (test burn inputs).

## Critical Issues Remaining

- **None.**

## High Issues Remaining

- **None** in scope for Phase 1. (True S8 power-cycle validation and external-network test are verification gaps, listed below — not code defects.)

## Medium Issues Remaining

- **Token stored as a compile-time constant** — follow-up in Phase 2 (move to user-editable secret; see §9).
- **Query-token accepted for mutations alongside header** — recommend purging query-token support (server file is protected → Phase-2 task).
- **Doc screen still uses a manual 2 s poll timer** rather than reuse of the central polling/SSE (behavior preserved intentionally this phase).
- **Track duplicate-watcher guard:** boot script now enforces singletons, but an accidental second manual `start_server.sh` while boot already ran would still need the cloudflared-first kill to converge (documented in script comments).

## Low Issues Remaining

- SSE latency under the Quick Tunnel is inherent (buffering) — accepted, polling covers it.
- `flutter server_base_url` + SP write is manual during rotation; an in-app "reconfigure" dialog already exists and is the operator path.
- Version string not bumped this phase (v1.2.0(3)); recommend bump on the next release commit.
- No `intl` localization layer; Arabic strings hardcoded (pre-existing).

## Not Tested / Pending

- **External cross-network test — PENDING** (no second independent network; all public-path traffic today rode the Cloudflare edge from the same upstream). Do **not** claim external-network robustness.
- **True S8 power-cycle** — not performed (risk); the boot entrypoint was executed directly, which is the same script/chain Termux:Boot runs. A real reboot remains recommended.
- **On-device UI-tap flows** — blocked by the device (INJECT_EVENTS denied + locked/Dozying screen): no visual/tap verification of job create/cancel/delete popups, DocScreen, novel/manga screens this session (API + endpoint-level only).
- **Long-run soak** (hours of polling), battery/memory stability over days.
- Render-state visual proof of the freshly-loaded job list on the still-connected device (screen lock).

## Final Recommendation

Accept Phase 1 as the fix for the startup race with the one caveat to keep on the record: run a **real reboot** and the **external cross-network** test before relying on unscheduled production use; both are one-command checks against the already-deployed scripts and would formally close the remaining verification gaps. Proceed to Phase 2 (auth hardening: runtime-configurable token + drop query-token) when the operator approves.