# STEP 10.1 — /events SSE Endpoint Authentication Report

**Date:** 2026-09-15
**Phase:** 10.1 — final hardening of the only MEDIUM finding (M1) from the FINAL_PRODUCTION_RELEASE_AUDIT: the `/events` Server-Sent Events endpoint answered 200 with no credentials, exposing job filenames/status/output URLs to anyone who could reach the server.
**Environment:** Production Galaxy S8 (`ce041714489da4b40c`) with repository workspace `/home/mohammed/Documents/ترجمه`.
**Scope:** require the existing shared-token auth (`X-Auth-Token` header only) on `/events`; no behavioural change to SSE framing, keepalive, reconnect, or polling; no token rotation; no app changes.

---

## 1. Scope

- Secure `/events` so unauthenticated clients receive **401** (no job data) instead of a live event stream.
- Reuse the existing, tested authentication machinery: `_authorized()` (constant-time `hmac.compare_digest`, `X-Auth-Token` header **only**, no query-string/Bearer support) and the global brute-force throttle (`_auth_failure_throttled()` / `_forbidden_response()`).
- Preserve every outbound SSE property the Android client already consumes: `Content-Type: text/event-stream`, `Cache-Control: no-cache`, keep-alive, `connected` bootstrap event, `job-update` broadcasts, `: keepalive` frames.
- Do not touch the token file, the Android app, or any router outside the single `/events` gate.
- Deliverables: deployment to S8, full focused regression, optional physical reboot, and this 18-section report with ONE verdict.

## 2. Phase 10 Baseline

- Repo commit `bdd74e5` (`main`); pre-change hashes (byte-identical repo↔S8):
  - `s8_server.py`     = `c3a2107cfe399b5c164274063f539b50`
  - `control_server.py` = `ccf9b3bd9067d1a6d75638aef22fe607`
  - `doc_translator.py` = `a09f350b5abd88dfe30ccd1cb4d51256`
- Auth internals: `_AUTH_MAX_FAILURES = 15` inside a 30.0 s window; 401 normally, 429 + `Retry-After: 30` once the window trips; a successful token resets the failure window (legit clients self-heal).
- `/events` gap: `do_GET` gates a `sensitive` route set through `_authorized()`; `/events` was missing from that set, so it streamed without authentication.
- Android client already caps the hole from the app side: `api_service.dart:436` sets `X-Auth-Token` on the `/events` request (`_connectSseStream`), with a 3 s reconnect loop (`_sseRetry`) and an independent 2 s polling fallback (`/jobs`, `/doc-jobs`) driven by `_pollTimer`.
- Transport for testing: `adb forward tcp:18010 -> tcp:8001` (and `18011 -> 8002`).
- Processes: s8_server 32068, watchdog 32069, tunnel_watchdog 32070, cloudflared 32147, control_server 22899.

## 3. /events Root Cause

`do_GET` builds a `sensitive` tuple covering `/`, `/dashboard`, `/logs`, `/jobs`, `/doc-jobs`, `/relay`, `/deepl-status`, `/doc-outputs/*`, `/outputs/*`, then calls `_forbidden_response()` on unauthorized requests. `/events` was absent, so `if path == "/events": return self._sse_stream()` executed before any auth check, handing out a live 200 stream — including every subsequent `job-update` (filenames, progress, `output_url`) — to anyone reaching the port.

## 4. Authentication Implementation

Unchanged; reused as-is:

- `_authorized()` reads only `X-Auth-Token`; compares with `_const_eq` (`hmac.compare_digest`) against `AUTH_TOKEN`; failures feed `_auth_failure_throttled()`, successes call `_auth_failure_reset()`.
- `_forbidden_response()` returns 401 (JSON `{"error":"unauthorized"}`, no data exfiltration) or 429 + `Retry-After` once over the brute-force limit.
- Secret distribution unchanged: `token.txt` (25 bytes on disk incl. newline; 24-char content) next to the script, mode 600; never printed/logged; absent from source, APK, and logs (Phase 10 static scans re-confirmed).
- Query-string tokens remain unsupported by design; `log_message` strips query strings so even a stray `?token=` never reaches logs.

## 5. Code Changes

Exactly **one line** in `s8/s8_server.py` (`do_GET` `sensitive` tuple):

```
sensitive = (path == "/" or path == "/dashboard" or path == "/logs"
             or path == "/jobs" or path == "/doc-jobs" or path == "/relay"
-            or path == "/deepl-status"
+            or path == "/events" or path == "/deepl-status"
             or path.startswith("/doc-outputs/") or path.startswith("/outputs/"))
```

Verified by `diff` against the pre-change live backup: the only delta is this one line (`933c933`). Post-change SHA-256 family: new md5 = `10fee5c7529df4a146f521e82e7afe3e`. No SSE handler, `sse_broadcast`, queue, keepalive, or route was modified.

## 6. Repository and S8 Deployment

- Repo-level validation first (Section 7-9) on a scratch instance (port 18020, fake token) from `/tmp/step10_1/lab`; `python3 -m py_compile` clean.
- On-device backup before deploy: `~/s8_server.py.pre10.1` (md5 `c3a2107c…`, verified via `run-as`), mirrored locally as `/tmp/step10_1/s8_server.py.pre10.1.bak`.
- Deployed via `adb push` + `run-as com.termux cp` (permission-correct owner `u0_a15`, chmod 755). Old bytecode `__pycache__/s8_server.cpython-314.pyc` removed.
- Restart via watchdog (kill current server PID; watchdog respawns): watchdog.log shows `[14:22:11] server not running, restarting (attempt 1/10) → server started (pid=4658) → [14:22:14] server restart successful`. Recovery ≈ 3 s. Exactly **one** `python3 s8_server.py` instance after settling (count via `ps | grep "[s]8_server.py"` = 1).
- Post-deploy sync: repo `10fee5c7…` == S8 `10fee5c7…`; `control_server.py` and `doc_translator.py` still byte-identical (`ccf9b3bd…`, `a09f350b…`). Server banner re-printed; 0 error lines after restart.

## 7. Unauthenticated /events Test

Loopback (18010) and public tunnel:

- No auth → **401**, body exactly `{"error": "unauthorized"}` — no job names, statuses, or URLs leaked.
- `/events` was previously 200 unauthenticated (M1). Now closed.
- Output-URL access closed too: `GET /outputs/<name>` without auth → 401 (regression of the existing gate, verified during the burn flow).

## 8. Invalid Token Test

- `X-Auth-Token: <wrong value>` → **401** in every variant tested (random wrong value, numeric-looking, near-miss).
- Brute-force throttle works on `/events` as on every protected route: 18 rapid bad attempts produced **15×401 then 3×429**; the 429 carries `Retry-After: 30`. Valid token immediately after → 200 (`/relay` 200), proving legitimate clients self-heal rather than being locked out.

## 9. Authenticated SSE Test

With a valid `X-Auth-Token`:

- Stream opens with the unchanged bootstrap: `event: connected\ndata: {}\n\n` (27 bytes) under `Content-Type: text/event-stream`, `Cache-Control: no-cache`, keep-alive.
- Live event delivery verified with a real production burn job (`40e0cfdbb640`, tv5.mp4 + tv5.srt, en→ar):
  - `event: job-update` `status: burning`, `progress: 75`
  - `event: job-update` `status: done`, `progress: 100`, `output_url`
  - `: keepalive` frame observed
- Result file downloaded with auth (200, 3,852,455 B): H.264 640×360, AAC, duration **26.000 s** preserved.

## 10. Query Token Bypass Test

- `GET /events?token=<anything>` → **401** (query strings are never accepted as credentials).
- `GET /events?token=dontleakme` over both loopback and the public tunnel → 401.
- Server log confirms query strings are stripped: request lines appear as `"GET /events"` with no `?token=…`; a repo-wide log grep for `token=|X-Auth-Token|Authorization|bad-token` returned **0** matches.

## 11. Android SSE Compatibility

- The Dart app already authenticates `/events`: `api_service.dart:436` `_sseRequest!.headers.set('X-Auth-Token', _authToken!);` in `_connectSseStream()`, followed by `Accept: text/event-stream`. **No app change required.**
- Reconnect on error/401: the stream loop catches failures and retries after `_sseRetry` (3 s) while listeners are active — a 401 from a stale/expired token therefore heals automatically once a valid token is configured.
- Event schema consumed by `_parseSseChunk` (`event:`,`data:`, `job-update`) is byte-identical to what the secured server emits (verified against the live capture in Section 9).
- On-device UI tap-through stays blocked (`SecurityException`/`INJECT_EVENTS`), so UI-level attestation is via code-path + wire-level evidence; the loopback SSE capture matches the Dart client's protocol exactly.

## 12. Polling Fallback

Independent of SSE and unchanged:

- `GET /jobs` with auth → 200; `GET /doc-jobs` with auth → 200 (used by the app's 2 s poll timer).
- Gates intact: `GET /jobs` no auth → 401.
- Consequence: if SSE were ever unavailable or unauthenticated on a given transport, the app's 2 s polling continues to reflect video and doc job state (the mitigation the app was built with).

## 13. Authentication Regression

Verification that the new gate did not weaken the surrounding routes:

- `/relay` no-auth → 401, auth → 200.
- `/jobs` no-auth → 401; `/doc-jobs` no-auth → 401 (by the existing tuple).
- Throttle: 401→429 transition at the designed boundary; `Retry-After: 30` present; self-heal on valid token confirmed.
- No token material anywhere in `server.log` (grep 0), path-only request lines, JSON-only error bodies.

## 14. Core Job Regression

Focused production pass on the deployed build:

- `/health` → 200 `{"status":"ok"}`.
- `/languages` → 200, **51** languages.
- `/translate-batch` en→ar → 200, correct Arabic.
- `/translate-novel` en→ar → job `f6b413b5b1f2` **done**; downloaded output is valid UTF-8 text, **0 U+FFFD** replacement chars (217 B / 120 chars).
- `/translate-manga` ja→ar (1 page) → job `7ae086ff08d9` **done**; output zip opens cleanly; output PNG embeds 267 Arabic (RTL) characters (RTL word-safety already proven under the unchanged `doc_translator.py` in Step 9.1).
- Post-restart `server.log`: **0** error/traceback lines after the restart banner (all 57 `error|traceback` grep hits are historical artifacts of earlier adversarial/concurrency phases, before the 14:22 restart).

## 15. Public Internet Regression

Public Quick Tunnel checks with the live `tunnel_url.txt`:

- Tunnel A (pre-reboot hostname `having-interesting-and-designated.trycloudflare.com`): public `/health` 200; public `/events` no-auth → **401**; public `/events?token=bogus` → 401; public authenticated `/translate-batch` → 200 Arabic.
- Authenticated public `/events` returns `HTTP/2 200`, `content-type: text/event-stream`, `cf-cache-status: DYNAMIC` — but the tunnel edge does **not** stream the SSE body to external clients (headers arrive, body is buffered and never delivured real-time; a 16 s read window yielded 0 bytes). This is a Cloudflare Quick Tunnel streaming property, not a server defect: the identical request over loopback/ADB delivers every event instantly (Section 9). Real app clients run on the same device and use the loopback server, so they are unaffected; the polling fallback (Section 12) covers any external/SSE-lossy network anyway.
- Tunnel B (post-reboot hostname `workstation-gotta-gather-charged.trycloudflare.com`, URL rotated as expected): public `/health` 200; public `/events` no-auth → 401; query-bypass → 401; auth SSE headers → 200 `text/event-stream` (same tunnel streaming characteristic).

## 16. Physical Reboot

Performed via `adb reboot` after all functional tests passed:

- `sys.boot_completed=1` within the first poll; server healthy at ~90 s post-boot.
- Boot chain (Termux:Boot `start_server.sh` → watchdog) launched cleanly: watchdog.log `[14:39:13] watchdog started (pid=12371)`; exactly **one** `python3 s8_server.py` (pid 12370).
- Running file retained the deployed hash `10fee5c7…` (fix persisted on flash).
- Post-reboot regression: `/health` 200; `/events` no-auth → 401; auth SSE → `connected`; `/translate-batch` → Arabic OK.
- Post-reboot topology: s8_server 12370, watchdog 12371, tunnel_watchdog 12372, control_server 12373, cloudflared 12417; ports 8001/8002 confirmed; token files intact (25 B & 14 B).
- Two server banners in `server.log` (lines 18867 restart, 18926 reboot) — both clean.

## 17. Remaining Limitations

- **Public tunnel SSE body streaming:** Cloudflare Quick Tunnel answers `/events` with correct 200/SSE headers to external clients but does not stream the body in real time; verified as a tunnel-edge behavior on the unchanged streaming path. App clients on-device use loopback (fully working); polling covers external/SSE-lossy paths. Does not affect the security fix.
- **Android UI automation:** tap-through blocked by Android policy (`INJECT_EVENTS`); SSE compatibility asserted at code + wire level (Section 11).
- **`flutter analyze`:** unusable on this Arabic workspace path (LSP `%D8%AC%D9%85%D9%87` bug); `dart analyze` is the supported substitute (clean at Phase 10). No Dart file changed this phase, so no re-run required.
- **No vertical/vertical jpn/kor manga fixture** beyond the single ja page; unchanged code path, previously covered (Step 9.1).
- **Token rotation** explicitly out of scope (Phase 6 addressed it; `token.txt` untouched here).
- **`/deepl-status`** remains behind auth (as built); no DeepL key handling changed.

## 18. Final Verdict

**PASS.**

The `/events` endpoint now fails closed: unauthenticated and query-string attempts return **401** with no data exposure; valid-token clients receive the unaltered SSE protocol (bootstrap, `job-update`, keepalive); the brute-force throttle bounds abuse with 429 + `Retry-After: 30` and self-heals on legit auth; polling fallback and all core jobs (health, languages, batch, novel, manga, video burn) regressed cleanly; and the fix persists across a physical reboot with a single-instance watchdog respawn. The one-line change (adding `/events` to the `do_GET` sensitive gate) is the entire delta versus the pre-change backup. Repository and S8 remain byte-identical; nothing was committed.