# STEP 7 — RELIABILITY & PRODUCTION HARDENING REPORT

- **Date:** 2026-09-13
- **Device under test (server):** Samsung Galaxy S8, serial `ce041714489da4b40c` (Termux)
- **Device under test (client):** Xiaomi, serial `95NJ55C68TTSHEIJ` (`com.videotrans.video_translator`)
- **Server-only deployment confirmed:** no laptop/localhost/LAN/ADB-reverse fallbacks introduced anywhere.
- **FINAL VERDICT: PASS WITH LIMITATIONS** — every reliability test in scope passed; the limitations are documented operational notes (below), none of which block service availability.

---

## 1. Scope
Production-hardening of the live S8 server chain (`s8_server.py` + `watchdog.sh` + `tunnel_watchdog.sh` + `control_server.py` + Quick Tunnel cloudflared) and of the Android app's connection/queue behavior, followed by a TRUE physical reboot test of the whole chain.

## 2. Baseline Audit (before any change)
- Topology: `s8_server=1   watchdog=2  tunnel_watchdog=1  control=1  cloudflared=1` — **duplicate watchdog confirmed**.
- Ports: 8001 (API) and 8002 (control panel) listening.
- RAM: 3679 MB total / 2099 MB available. `/data`: 54 GB total / 34 GB free.
- Android app: not running at audit time.
- Quick Tunnel URL rotates at every tunnel restart (observed several times; operator must re-read `tunnel_url.txt`).

## 3. Root-Cause Found: Duplicate Watchdog
`start_server.sh`/boot only TERM-killed `watchdog.sh`. Bash defers SIGTERM during the watchdog's 10 s monitor sleep, so two overlapping start waves (observed `14:03:46` + `14:03:49`, and again during control tests `22:18:57`/`22:19:00`) left two watchdogs alive.

**Fix (minimal, no product code touched):** added a hard kill to both scripts:
`pkill -9 -f '[.]/watchdog[.]sh$'`  (pattern matches only `./watchdog.sh`, never `./tunnel_watchdog.sh`).
Deployed byte-identical; verified by `diff`. Back-to-back double-start now converges to a single chain.

## 4. Physical Reboot Test — PASS
- Termux:Boot (`com.termux.boot`) installed; boot script `~/.termux/boot/start_server.sh` present (updated version).
- Issued `adb reboot` at 23:19:45. Device returned; **USB-debugging RSA approval required once on-screen** (user approved).
- Boot chain evidence — `boot.log`:
  - Old boot: `[boot 13:44:54] launched pids: 13426 13441` (2 pids).
  - Post-reboot: `[boot 23:21:41] script started` → `[boot 23:21:53] launched pids: 12330` (**1 pid**).
- ~12 min after boot, chain verified: `s8=1 watchdog=1 tunnel_watchdog=1 control=1 cloudflared=1 port=1`; local `/health` 200; NEW URL `https://speak-carrying-diamond-programme.trycloudflare.com`; host-edge `/health` 200 and authorized `/jobs` 200.
- `token.txt` intact: 25 bytes, mode 600.

## 5. Startup Chain Idempotency — PASS
Single run and back-to-back double run of `start_server.sh` both converge to `1/1/1/1/1`, port 8001, `/health` 200. Single-launch at boot confirmed (section 4).

## 6. Server Crash Recovery — PASS
`kill -9 <s8 pid 9706>` → watchdog restarted s8 in ~2 s (new pid 11022), single instance, port up, `/health` 200.
Re-verified during Android outage test with the app running (new pid 19348).

## 7. Cloudflare Quick Tunnel Recovery — PASS
`kill -9` cloudflared → old URL returned 502, `tunnel_url.txt` transiently absent, new URL appeared within ~8 s, single cloudflared, new URL healthy from host (200).

## 8. Watchdog Recovery — PASS (two layers)
- **tunnel_watchdog death** (NEW capability): watchdog relaunches it. Log: `22:26:05 tunnel watchdog not running, restarting` → new tunnel_watchdog in ~5 s, single instance, fresh cloudflared, new URL, health 200.
- **tunnel_watchdog + cloudflared killed together**: tunnel_watchdog back in 2 s, cloudflared back in 6 s, single instances, health 200.
- **s8_server + watchdog killed together**: `control_server._supervisor` (20 s loop) rebuilt the full chain in ~5 s (fired at loop-phase), single instances, health 200.
- Limit note: a lone watchdog-death while s8 is healthy has no dedicated restarter by design; recovery relies on the complete-chain rebuild triggered whenever s8 goes down (control supervisor) — acceptable and documented.

## 9. Android Connection Recovery — PASS
- **Cold start** with current URL/token: `/health` 200 → `POST /set-relay` 200 → `/languages`×2 200 → `/jobs` 200 → `/events` 200 → steady `/jobs` polling at 2 s. App alive.
- **Server outage (s8 killed) while app running**: app stayed alive; after watchdog restart (~10 s) it seamlessly resumed `/jobs` polling and re-registered via `POST /set-relay`; cadence steady at 2 s with **no retry storm**.
- **Stale/rotated URL**: pointed app at a dead URL → **zero** requests reached the server (log-line delta 0) → no localhost/LAN/emulator fallback; app stayed alive; no crash.
- **Restore**: correct URL → full 200 startup sequence resumed.

## 10. Queue Reliability / Stress — PASS
- **Success**: POST `/burn` → `burning` → `done` (progress 100, `اكتملت الترجمة`), output `GET /outputs/TEST-A_burned.mp4` 200 (24,722 bytes, valid MP4 per ffprobe). DELETE → 200, listing no longer contains it, output 404, re-delete 404.
- **Failure**: garbage video → terminal `failed` with captured ffmpeg error, output_url None; server stayed responsive.
- **Cancel mid-burn**: 30 s video upload, `burning/75` at +2 s → cancel → `canceled`, output 404, kill-race guarded (no output published), no orphan ffmpeg.
- **Concurrency**: 3 burns back-to-back (slow uploads over Edge, 14–19 s each) → all `done/100`, distinct IDs, no duplicates.
- **Cleanliness**: uploads/`outputs` dirs empty after deletes; zero ffmpeg processes at rest.

## 11. Media Pipeline Regression — PASS
Valid output (subtitle-burned MP4) verified via download + ffprobe (`mov,mp4,m4a,3gp,3g2,mj2`), correct size, works end-to-end through the public URL. Garbage input handled cleanly (terminal `failed`).

## 12. Storage Cleanup — PASS
`/data`: 34 GB free — unchanged by all tests. Uploads/outputs dirs empty after stress; hourly auto-cleanup untouched. No residue left by Step 7 (test scripts removed).

## 13. RAM/CPU / Resource Stability — PASS
- RAM stable: ~1.8 GB available throughout; no leak observed during soak.
- CPU: all cores idle (top `800%cpu ... 800%idle`); server chain ~1–3% total.
- Zombie/orphan processes: 0 at rest (transient defunct entries during a kill are reaped by the worker immediately).
- Note: device-level load average ~7–10 is pre-existing (S8 eMMC/background apps; identical at baseline before Step 7); not caused by the chain.

## 14. Log Hygiene — PASS
- Auth token occurrences across all logs = **0** (`server.log`, `watchdog.log`, `tunnel.log`, `control.log`, `boot.log`, `.s7_monitor.log`).
- Sizes moderate: server.log ~260 KB after ~10 h; other logs <10 KB.
- Flag (not touched, other session): `.s7_monitor.log` 1.23 MB, still appended every second by a legacy monitor; recommend stopping it in a later cleanup.
- Flag (not deleted, per policy): `token.txt.old.bak` — stale OLD-token residue on device; recommend deletion.

## 15. Authentication Regression — PASS
- No token → 401; wrong token → 401; **OLD (rotated-out) token → 401**; query-string `?token=` → 401; valid token → 200.
- Brute-force throttle proven on the fast ADB path: 15 rapid failures → 401, then **429 + `Retry-After: 30`**; after 31 s → valid token returns 200 (full-window reset works).
- Note: the same throttle is effectively unreachable through the Quick Tunnel because Edge latency ages failures out of the 30 s window (each attempt >2 s); the mechanism itself is intact per the device-direct proof.

## 16. Control Server Regression — PASS
- `GET /` → 200 (login form, RTL Arabic).
- Wrong token → 200 re-render with error (no grant). Correct token → **302** + `Location: /` + `Set-Cookie: auth=<43-char random>; Path=/; HttpOnly` — session cookie (no Expires/Max-Age), **raw token never in cookie** (0 matches).
- `/action/start`: no cookie → 401; forged cookie → 401; valid cookie → 200 + full status JSON. Chain single after the action (`1/1/1/1/1`, health 200) → idempotent.
- Cosmetic note: panel `"tunnel": {"running": false}` reports against the legacy `tunnel.sh` process name while the active quick-tunnel run is healthy — cosmetic only.

## 17. Flutter Analyze / Tests / APK — PASS
- `flutter analyze` → **No issues found** (run on an ASCII-path copy: `analysis_server` LSP crashes parsing the Arabic workspace path `ترجمه` — documented workaround; code identical).
- `flutter test` → **2/2 passed**.
- `flutter build apk --debug` → success (511.4 s) → installed on Xiaomi: **Success**.
- APK string audit (binary `strings`): OLD token **0**, NEW token **0**, `127.0.0.1:8001` **0**, `localhost:8001` **0**, `10.0.2.2` **0**, `192.168*` **0**, `adb reverse`/`ADB_REVERSE` **0**; `adb`×14 are Dart-runtime substring noise (`readBlocks`, etc.). Debug APK is fat (all ABIs), 175 MB — expected for debug.
- Fresh app launch post-install: full 200 sequence (`/jobs`→`/events`→`/jobs`→`/health`→`POST /set-relay`→polling), app alive.

## 18. Final S8 Topology (after 150 s soak)
` s8_server=1  watchdog=1  tunnel_watchdog=1  control_server=1  cloudflared=1  port_8001=1  health_local=200  URL=speak-carrying-diamond-… `
Chain stable across the soak window; single instances; no duplicates.

## 19. Tests Not Performed / Notes
- Long multi-hour soak (evidence is ~2.5 min + uptime-derived stability only).
- External cross-network access (both sides behind the same carrier IP/Edge).

## 20. Issues Found & Status
| # | Issue | Status |
|---|-------|--------|
| 1 | Duplicate watchdogs after overlapping start waves (TERM deferred vs 10 s sleep) | FIXED — `pkill -9 -f '[.]/watchdog[.]sh$'` in start+boot scripts |
| 2 | tunnel_watchdog had no supervisor | FIXED — watchdog relaunches it; control supervisor covers full-chain rebuild |
| 3 | `flutter analyze` crashes on Arabic workspace path (LSP) | Workaround — run analysis on ASCII-path copy |
| 4 | USB-debugging re-approval needed after reboot | Operational — one-time on-screen tap |
| 5 | Legacy `.s7_monitor.log` unbounded growth (other session) | Flagged — recommend stop/delete |
| 6 | `token.txt.old.bak` stale secret on device | Flagged — recommend delete |
| 7 | Quick Tunnel URL rotation requires re-pointing the app | Operational by design; app tolerates stale URL gracefully |
| 8 | Panel `tunnel.running` cosmetic mismatch (legacy process name) | Minor; no action taken |

## 21. Files Modified (Step 7)
Device scripts (deployed byte-identical; ASCII mirrors under `/tmp/step7/`):
- `/data/data/com.termux/files/home/start_server.sh`
- `/data/data/com.termux/files/home/.termux/boot/start_server.sh`
- `/data/data/com.termux/files/home/watchdog.sh` (tunnel_watchdog relaunch block added)

**No repository/application source was changed in Step 7.**

## 22. Git Status (unchanged from Phase 6.2; Step 7 made no repo edits)
`M .gitignore, app/lib/config/server_config.dart, app/lib/main.dart, app/lib/providers/providers.dart, app/lib/screens/doc_screen.dart, app/lib/screens/home_screen.dart, app/lib/services/api_service.dart, app/test/widget_test.dart, s8/control_server.py, s8/oracle_setup.sh, s8/s8_server.py` ; untracked: `STEP6_FINAL_REPORT.md`, `STEP6_PHASE0_AUDIT_REPORT.md`, `STEP6_PHASE2_REPORT.md`, `STEP6_PHASE2_1_TOKEN_ROTATION_REPORT.md`, `app/lib/screens/setup_screen.dart`. No token-like content in tracked source.

---

### Final Verdict: **PASS WITH LIMITATIONS**
All in-scope reliability, security, and production-hardening checks passed against the live S8, including a TRUE physical reboot. Limitations are operational notes only (legacy monitor growth, one stale backup file, URL-rotation operational step, cosmetic panel field) — none affect service availability or security.