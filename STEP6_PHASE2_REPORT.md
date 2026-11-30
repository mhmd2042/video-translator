# STEP 6 — Phase 2 Report: Authentication & Security Hardening

Date: 2026-09-12 · Project: Video/Doc translation relay (Android app + S8 on-device server + LAN control panel)

## Overall Verdict

PASS. Authentication and exposure hardening is implemented, deployed, and verified live on
both real devices (S8 server, Xiaomi app). The production token is out of all source code and
out of the APK; every protected endpoint rejects query-string tokens, all credential compares
are timing-safe, a global brute-force rate limit with `Retry-After` is enforced, and all token
literals have been removed from logs/media. A genuine pre-existing vulnerability — the old
server authenticated **only via a query string `?token=` value** (which leaked the secret into
access logs, proxies, and browser history) — was found during the audit and eliminated. Switching
to header-only auth is a deliberate, verified, source-behavior change; the Android app wire
protocol is unchanged (`X-Auth-Token`), so compatibility was preserved while removing the leak.

## Scope & Constraints Honored

- S8 remains the only production server; no new infrastructure.
- `X-Auth-Token` header compatibility preserved (app and automation unaffected).
- No compile-time token kept anywhere; secret now lives ONLY in `HOME/token.txt` (rotatable) and
  the app's runtime private storage (SharedPreferences).
- Never printed/exposed the real token during the work — only lengths, SHA-256 prefix, and
  compare results are referenced here.
- No commits/pushes were made (working tree still uncommitted, as mandated by the project rules).
- No unrelated functionality was modified; protected files untouched
  (`video_job.dart`, `doc_job.dart`, `local_transcriber.dart`, `relay_server.dart`).
- Real Android + S8 regression tests were run; see "Regressions".

## Audit Findings (pre-hardening)

| # | Server | Severity | Finding |
|---|--------|----------|---------|
| 1 | s8_server.py (8001) | **Critical** | `_authorized()` authenticated **from the query string only**: `query.get("token", [""])[0] == AUTH_TOKEN`. Any protected resource was reachable by appending `?token=<secret>` — and the secret then appears in access logs, proxy/CDN logs, and browser history. Confirmed by history: access log contained 20+ real-token query requests returning 200. |
| 2 | s8_server.py | Critical | `AUTH_BASE_TOKEN = os.environ.get("AUTH_TOKEN", "<literal>")` embedded the real token as a source fallback (visible in source, in the old APK strings, and in git history). |
| 3 | Both servers | High | Credential checks used `==` (plain string compare) — timing side-channel. |
| 4 | Both servers | High | No rate limiting / throttling on failed auth attempts (unrestricted brute force). |
| 5 | control_server.py (8002) | High | Login set the cookie to the **raw token** (`Set-Cookie: auth=TOKEN`) instead of a session id. |
| 6 | s8_server.py | Medium | No fail-closed behavior: token resolution had a baked-in fallback (related to find #2). |
| 7 | App (`api_service.dart`) | Medium | Token was a `static const` compiled into the binary (extractable via `strings`) and identical for every install. |
| 8 | App | Info/Medium | Old server would accept the token from the URL; the app never used `?token=` (headers only) — good, but the server leaked it anyway (find #1). |

Already-sound items (kept as-is): query strings were stripped from *new* log lines after phase-1
hardeners; POST/DELETE 401 responses drain the request body (no connection reuse confusion);
`/health`, `/tunnel-url`, `/languages`, `/events` are public by design (needed pre-auth /
read-only feed); access logging on the control server is suppressed.

## Critical Finding (exact)

The pre-hardening `_authorized()` in `s8_server.py` was:

```python
def _authorized(self) -> bool:
    query = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
    return query.get("token", [""])[0] == AUTH_TOKEN
```

Effect: presenting the token as `?token=` in the URL was sufficient for any protected route. The
token therefore ended up in the on-device access log 20+ times during earlier phases. That
historical log content was purged (files truncated, in-memory buffer cleared via clean restart),
and the new server provably refuses query tokens.

## Changes

### s8_server.py (port 8001)
- Token pipeline: `token.txt` (same dir as the script, `chmod 600`) → env `AUTH_TOKEN` →
  **fail-closed empty string**. No literal in source. Line 165 is now
  `AUTH_BASE_TOKEN = os.environ.get("AUTH_TOKEN", "")`; `_resolve_auth_token()` at line 168.
- All credential compares via `hmac.compare_digest`.
- Global brute-force throttle: sliding window deque (`_AUTH_FAILURES`), 15 failures per 30 s →
  `429` with `Retry-After: 30`; success resets the window. *Deliberately global* because the
  Quick Tunnel edge presents every remote client as 127.0.0.1 (per-IP throttling impossible here).
- `_forbidden_response()` used by every protected GET list, every mutation, and DELETE; sensitive
  GET + POST + DELETE routes all reject query-string tokens (header only).
- Log line sanitization continues to strip query strings (new lines no longer carry URL token
  remnants).

### control_server.py (port 8002)
- Removed the embedded token literal; `_resolve_auth_token()` reads `HOME/token.txt` then env.
- Login now issues a session cookie: `SESSION = secrets.token_urlsafe(32)`, `Set-Cookie:
  auth=<session>; Path=/; HttpOnly` — the raw token is never emitted.
- Header (`X-Auth-Token`) vs cookie (`auth`) both compare via `hmac.compare_digest`.

### Android app (`app/lib/`)
- `api_service.dart`: removed `static const authToken/authHeaders`; token now held in runtime
  memory, loaded from SharedPreferences key `auth_token` at startup; exposed as instance
  `authHeaders` (empty when unset), `configuredAuthToken`, and `setAuthToken()` (persists to SP).
  SSE (`/events`) sends the header only when a token is configured.
- `home_screen.dart`: server-connect dialog gained an optional token field (obscured,
  `مفتاح الوصول (اختياري)`, hint `X-Auth-Token`, caption stating device-only storage); saved to
  the service before reconnecting.
- `doc_screen.dart`: download header now uses the instance `authHeaders`.

### Server boot/ops
- `start_server.sh` gains a `pkill -9` sweep for watcher/tunnel processes so manual or
  boot-over-live-stack restarts converge to a single supervisor chain (verified).
- Historical token-bearing logs purged; stack restarted clean.

## Token Migration

- Real token is 13 characters. Recovered from git history, written to `HOME/token.txt`
  (no trailing newline after `tr -d '\r\n'` on reads → 13 valid chars; file itself 14 bytes incl.
  newline). SHA-256 prefix `a723c2470c7f2df7`. `chmod 600`.
- Rotation path = replace `token.txt` + restart server (or restart the whole chain); the app
  already reads its key from SharedPreferences.
- Verified the debug APK contains **zero** occurrences of the old constant:
  `strings app-debug.apk | grep -cE '[0-9]{8,}mhmd'` → `0`.

## Tests

| Test | Result |
|------|--------|
| `dart analyze` | No issues found |
| `flutter test` (app/widget_test.dart) | 2/2 passed |
| `flutter build apk --debug` | Built successfully |
| APK strings scan for token | 0 matches |
| Deployed-source scan for token literal | 0 matches (`AUTH_BASE_TOKEN = os.environ.get("AUTH_TOKEN", "")`) |
| Distinguish original vs hardened source | verified via wc -l and structure grep |

## Regressions (live, both devices)

Server auth battery over the public tunnel:
- `/health`, `/tunnel-url`, `/languages` public → 200 (no auth).
- `/jobs` no header → 401; wrong header → 401; correct header → 200.
- `/jobs?token=<wrong>`; `/jobs?token=<real>` → **401** (query banned).
- `POST /translate-batch?token=` (no header) → 401; with valid header → 400 (auth passes,
  body validation rejects empty segments — proves auth is evaluated first).
- Throttle: 22 rapid wrong tokens on localhost → first 15 × 401, then 429 with
  `Retry-After: 30`; one correct token after the burst → 200 (window reset). Verified exact
  threshold.
- Log hygiene after battery: `?token=` in log = 0; `[a-zA-Z0-9]{8,}mhmd` = 0; no `X-Auth`
  header lines logged; access log shows sanitized `"GET /jobs"`.

Operational topology (S8): single `s8_server.py`, single `watchdog.sh`, single
`tunnel_watchdog.sh`, single `control_server.py`, single `cloudflared`; port 8001 listening;
fresh tunnel URL written to `tunnel_url.txt` (all previous stale watchers force-killed, verified).

Xiaomi app (new APK + `auth_token` in SharedPreferences):
- Cold start with token: `/health` 200 → `POST /set-relay` 200 → `/languages` 200 → `/jobs` 200 →
  `/events` (SSE) 200 → `/jobs` polling 200. Every protected call accepted the header token.
- Cold start with token **cleared**: `POST /set-relay` 401, `/jobs` 401 (continuous), while public
  `/health`, `/languages`, `/events` still 200 — degraded-but-live, no crash, error UI path active.
- Restoring the token → all calls 200 again within one startup cycle.

Content pipeline (curl with header, over the tunnel):
- `POST /burn` (multipart video + SRT, authed) → `{"job_id":..., "status":"burning"}`.
- Poll `/jobs` → `status:"done"`, `progress:100`, output URL set (~1.2 s burn). Upload file,
  mirrored SRT, and output MP4 all present on S8 (`data/uploads`, `data/outputs`).
- `GET /outputs/<file>` authed → 200, byte-for-byte identical to on-device file; without auth → 401.
- `GET /doc-jobs` (authed) → 200.
- `DELETE /jobs/<id>` (authed) → 200 and zero leftover files on device; without auth → 401.

Control server (port 8002, on-device loopback):
- `POST /login` with correct token → 302, `Set-Cookie: auth=JG1ybS0S…; Path=/; HttpOnly`,
  cookie length 43, `cookie_is_token = NO` (session id, never the raw token).
- `POST /login` wrong token → 200 re-render with «مفتاح خاطئ».

## Files Modified

- `/data/data/com.termux/files/home/s8_server.py` (device) — hardened, deployed.
- `/data/data/com.termux/files/home/control_server.py` (device) — hardened, deployed.
- `/data/data/com.termux/files/home/token.txt` (device, new, chmod 600, 14 bytes).
- `/data/data/com.termux/files/home/.termux/boot/start_server.sh` (device) — `pkill -9` sweep.
- Local sources: `/tmp/step6/s8src/s8_server.py`, `/tmp/step6/s8src/control_server.py`.
- Local token: `/tmp/step6/token.txt` (14 bytes, sha16 prefix `a723c2470c7f2df7`).
- Original (pre-hardening) sources preserved: `/data/local/tmp/s8_server.py` (2026-08-25),
  `/data/local/tmp/control_server.py` (2026-08-19) and pulled to `/tmp/step6/orig/`.
- App (uncommitted): `app/lib/services/api_service.dart`, `app/lib/screens/home_screen.dart`,
  `app/lib/screens/doc_screen.dart` (+ pre-existing edits to `config/server_config.dart`,
  `main.dart`, `providers.dart`, `test/widget_test.dart`).

## Issues Remaining

### Critical
- None.

### High
- **Legacy token rotates only by file replacement + restart** (no API for rotation). The old
  literal still exists in git history (`bdd74e5` app source) — anyone with repo access knows the
  legacy value, so the operator should rotate the token now that the mechanism exists. Retrieval
  of the old value from git was how the migration was performed; treat that value as compromised.
- **Global throttling, not per-source-IP**: unavoidable under Quick Tunnel (remote IPs collapse to
  127.0.0.1). Mitigated by constant-comparison + 13-char entropy + 429 backoff; a future
  Quick Tunnel → named tunnel with real client IPs would allow per-IP limits.

### Medium
- control_server (8002) is HTTP-only on the LAN (no TLS). Acceptable within the home network;
  documented.
- Historical leak: the pre-hardening access log contained the real token 20+ times. Purged from
  the live logs, but any TAKEN copies (e.g. an operator backup of `server.log` from before
  2026-09-12 18:0x) still contain it and should be deleted or the token rotated.
- SSH/ADB-side tooling (inspect scripts) on `/data/local/tmp` are harmless but removable.

### Low
- Boot-over-live-stack restart leaves a brief duplicate-watcher window before the `-9` sweep
  converges (things settle within seconds; a real reboot never produces it).
- Log-line sanitizer drops the ` HTTP/1.1` suffix on query-bearing lines (cosmetic).

## Not Tested / Pending

- **External (cellular / non-home-Wi-Fi) access** to a tunnel URL — not exercised; do not claim
  WAN reliability.
- **True device power-cycle reboot** of the S8 — tested via executing the boot entrypoint for a
  clean start, but not an actual AC off/on. The `TERMUX:Boot`-triggered path is assumed correct.
- **UI tap-through** of the new token field dialog — input injection is blocked on the Xiaomi
  (`INJECT_EVENTS` SecurityException); the field was verified via uiautomator dump and by the
  fact that SP `auth_token` flows into working authed calls, but physical-button flow wasn't tapped end-to-end.
- Long VPN/IDLE soak (tunnel lifespan, watchdog recovery over hours).

## Final Recommendation

Ship it. Deploy step-by-step:
1. Rotate the token now (`token.txt`; note the old literal is public knowledge via git history).
2. Retest quickly via the battery above if the token changes (auth paths are unchanged).
3. Use a named (`--url` reserved) Cloudflare tunnel when cross-network clients are required, so
   per-IP rate limiting can replace the global throttle.
4. Keep the app's `auth_token` in SharedPreferences; if token-rotation-in-app is ever needed,
   add a settings field — the plumbing (`setAuthToken`) already exists.
5. Add TLS to control_server only if LAN exposure grows beyond the home network.
6. Re-run at least the cold-start + burn regressions after any future tunnel/token change.