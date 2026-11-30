# STEP 9 — Fix & Stabilization Report

Date: 2026-09-15 (S8 server local time) · Server: Samsung Galaxy S8 (`ce041714489da4b40c`, `com.termux`)

## 1. Scope
Fix and stabilize the issues surfaced in STEP 8 (verdict PASS WITH LIMITATIONS):
- **A (MEDIUM)** transient `/translate-batch` responses returning HTTP 200 with an *empty* translation for all languages (~2.5 min on STEP 8 test day, self-recovered, never reproduced).
- **B (LOW)** unauthenticated `GET /relay` exposing relay host IPs, port and `last_error`.
- **C (LOW)** manga Arabic RTL wrapping that split words mid-word.
- **D (LOW)** a one-off "5 miles" → «جنيه إسترليني واحد» ("one pound sterling") provider quirk.
- **E (LOW)** `BrokenPipeError` tracebacks in `server.log` on client disconnect.

Followed by focused regressions: translation, provider fallback, media (burn + doc), cancel & failure, security, Android, Flutter/APK, S8 topology & reliability; then a cleanup review, git status, and a single final verdict.

**Rules honoured:** S8 is the only production server; no localhost/127.0.0.1/10.0.2.2/ADB-reverse/LAN fallbacks added to any client path; Cloudflare Quick Tunnel retained (no domain / Named Tunnel); no token rotation; no commits/pushes/history rewrites; no secrets printed (only lengths/hashes/counts/HTTP codes); no protected models/services modified (`video_job.dart`, `doc_job.dart`, `local_transcriber.dart`, `relay_server.dart`); untestable items reported PENDING; no invented results.

## 2. STEP 8 Baseline
- STEP 8 verified end-to-end: transcription (real speech accurate, SRT structural audits clean), translation (all languages + edge cases correct), provider fallback (relay circuit open → direct Google), Arabic RTL burn (OCR-verified), novel txt+epub, manga 3-page zip, cancel/failure/concurrency/cleanup, security (401s), Flutter analyze/test/build, APK strings.
- STEP 8 issues fixed in this step are listed in Section 1 (A–E).
- Repo vs device note: STEP 8 found `s8/s8_server.py` (repo) == deployed device copy (identical) and `s8/doc_translator.py` (repo, 21,853 B, newer PIL preprocessing/inpainting/stroke-outline rendering) was **never deployed** — the running device `doc_translator.py` is the older 19,546 B copy. **STEP 9 fixes were applied to the RUNNING (deployed) files** and the same targeted fix hunks were applied to the repo copies to keep them aligned where possible.

## 3. Environment and Devices
- **Server:** S8, SM-G955F (aarch64), Termux; `s8_server.py` port 8001, `control_server.py` port 8002, watchdog, `tunnel_watchdog.sh` + Cloudflare quick tunnel (URL rotates, re-read from `$HOME/tunnel_url.txt` before every public test).
- **Tools:** ffmpeg 8.1.2, tesseract 5.5.3 (ara/eng…), PIL 12.3.0 with **raqm=True**, NotoNaskhArabic-Regular.ttf, whisper.cpp v1.5.5 `main` + `ggml-base.en-q8_0.bin`, Python stdlib only for the server.
- **Client:** Xiaomi `95NJ55C68TTSHEIJ`, `com.videotrans.video_translator`, SP file `shared_prefs/FlutterSharedPreferences.xml` (`flutter.server_base_url`, `flutter.auth_token`); UI tap injection blocked (no INJECT_EVENTS) → Android verification via SP + HTTP + logs.
- **Auth:** shared token in `$HOME/token.txt` (device) / `/tmp/step8/token.txt` (test host) — never printed; hash-checked equal on both.
- **Repo file status:** `s8/s8_server.py` (57,737 B) and `s8/control_server.py` (15,786 B) are **byte-identical to deployed** (MD5 hash-verified). `s8/doc_translator.py` (21,853 B) is the newer undeployed variant; its `_wrap_rtl` fix hunk is identical to deployed, but the file as a whole differs (112 lines across 3 hunks: preprocessing, stroke-outline rendering, and _render_block font-selection — the repo version's `_render_block` uses a descending-size loop and skips drawing when text cannot fit, rather than the deployed version's ascending-size shrink loop). The repo doc_translator is a standalone newer development copy; the deployed version remains the active runtime copy.

## 4. Pre-Fix State (code inspection)
- `_translate_all` chain: DeepL (no key configured) → phone relay (circuit breaker, 3 fails → 120 s open) → direct Google (`_GOOGLE_PACE = 0.5`, 429 → 300 s block) → Bing (`deep_translator`) → MyMemory.
- Every leg *raises* on empty (verified: `_translate_raw` retries ×5 then raises; `_translate_relay`/`_translate_bing`/`_translate_mymemory` raise on empty). Therefore `_translate_all` **cannot** return `""` today.
- `translate_segments` (the ONLY consumer) receives a batch, joins segments with `\n`, translates, then aligns `parts = translated.split("\n")`:
  - if `len(parts) == len(batch)`: `results[id] = part.strip()` — **an empty line inside a provider reply silently becomes `results[id] = ""`** (i.e. HTTP 200 with an empty translation).
  - if misaligned: per-segment re-translate, which **caches `tr` even when `tr == ""`** (potential silent cache poison).
  - Neither path validated empties for segments that genuinely required translation.
- Root-cause category of the STEP 8 200+`""` window = an **empty slot passing through the alignment/per-segment path without validation** (no retry, no error, no log). The exact transient instance was not live-reproduced (it self-recovered); its reachable semantics were replicated and then eliminated.

## 5. Empty Translation Investigation
On-device in-process probe against the deployed module (all legs instrumented):
- With Google live: all 9 langpairs (en/fr/de/es/ru/ja→ar, ar→en, en→fr, `zz`→ar, numbers+names) served by Google, all non-empty.
- With Google monkeypatched to raise (simulated outage): relay → Bing → MyMemory; **MyMemory served non-empty** for every pair (including ar→en, en→fr); Bing raised.
- Bing leg is currently **non-functional**: `deep_translator` (MicrosoftTranslator) raises `You have to pass your api_key` — i.e. dead but harmless (raises → cascade continues). It can therefore not have produced the STEP 8 pound-sterling string.
- Conclusion: no leg returns `""`; the only `200 + ""` reachable path pre-fix was the un-checked empty slot in `translate_segments` (alignment branch and ""-caching per-segment branch). Both were addressed.

## 6. Empty Translation Fix
Narrow change in `translate_segments` (deployed + repo `s8_server.py`):
1. After each batch is aligned, validate **every segment that was actually queued for translation**: if `results[id]` is empty/whitespace → **one uncached retry** via `_translate_all(text, src, tgt)`; if still empty → raise `RuntimeError("empty translation for segment …")` → handler returns **502 with a clear message** (logged), never `200 + ""`.
2. **Never cache empty results** (both the joined batch key and the per-segment key).
3. Passthrough behaviour untouched: empty source, whitespace-only, digits-only, `src == tgt`, and Arabic-only sources still return the source text verbatim and are never queued.
4. Bounded: exactly one extra provider call per affected segment (no retry storm); existing pacing (Google) and circuit breakers (relay) are respected because recovery goes through `_translate_all`.

In-process verification (4 fixture classes, run twice independently): (a) glitch-then-recover → single retry produces the translation, exactly 2 provider calls; (b) provider persistently empty for one segment inside a multi-segment batch → clean 502 raise with exactly 2 calls per affected segment (bounded), nothing cached; (c) empty-result combined with batch alignment → retry succeeds or raises deterministically (no silent passthrough); (d) passthrough set untouched and cache hits still served at zero cost. Second-pass harness (`empty_guard_harness.py`) against the real deployed module: **20/20 PASS** (including non-empty cache verified, error-message segment-id check, no provider-call storm, no cache poisoning).

## 7. Translation Regression
First run: **14 cases** over the **public tunnel** (authorized header `X-Auth-Token`) after deploy+restart — all HTTP 200 with correct texts, **no empty translation for any translatable segment**:

| case | result (sample) |
|---|---|
| en→ar | «صباح الخير، كيف حالك اليوم؟» |
| fr→ar | «صباح الخير، كيف حالك؟» |
| de→ar | «صباح الخير، كيف حالك اليوم؟» |
| es→ar | «صباح الخير، كيف حالك؟» |
| ru→ar | «صباح الخير، كيف حالك اليوم؟» |
| ja→ar | «صباح الخير. الطقس جميل اليوم.» |
| ar→en | "Hello world, this is a test translation." |
| en→fr | «Bonjour, comment vas-tu aujourd'hui ?» |
| en→ar (digits 123, John Smith) | «اختبارك الآلي المكون من أرقام 123 وأسماء مثل جون سميث…» |
| en→ar (repetition) | «كرر تكرار تكرار اختبار واحد اثنين.» |
| passthrough mix ("" / "   " / "312" / Arabic / "Hello!") | ids a,b → `""`, c → `312`, d → «مرحبا», e → «مرحبا!» (exact passthrough) |
| 3200-char single segment | full translation, non-empty |
| multi-segment batch (3 ids) | all three per-id translations correct |
| src == tgt (en→en) | verbatim passthrough |

**Second independent pass** (this session, via `adb forward` localhost transport — public path currently unreachable due to Cloudflare edge connectivity issue; see Section 20): **13 additional cases** (T1–T13): en→ar (short, long 1440-char, multi-id, numbers, names, punctuation, repetition, empty, Arabic passthrough), fr→ar, ja→ar, aggressive edge-case (✱ Ѐ éè "Müller" 42) — all HTTP 200, all texts correct, **no empty translation returned**, cache hit path confirmed (5 rapid identical requests all 200 non-empty, server showed exactly 1 provider call).

## 8. Provider Fallback Verification
- **Live:** with no relay registered, `/translate-batch` succeeds via direct Google (open-circuit fallback intact).
- **Simulated Google outage (in-process):** MyMemory takes over correctly for all pairs including ar→en and en→fr.
- **`/set-relay` LAN filter:** registering `["8.8.8.8","172.16.1.200"]` was echoed back but the `/relay` snapshot contains **only** the LAN address `172.16.1.200` (non-LAN host is dropped server-side).
- **New observation:** Bing leg is currently dead (`deep_translator` requires `api_key`); harmless because it raises and the cascade continues, but Bing is effectively removed from the chain for now (Section 25).

## 9. /relay Security Review
- Pre-fix: `GET /relay` (no auth) disclosed `hosts` (private LAN IPs), `port`, `last_error` → **LOW info disclosure**.
- Consumers: (a) `control_server.py` polls `http://127.0.0.1:8001/relay` (localhost on S8) for the panel; (b) app `fetchRelay()` in `api_service.dart` is **dead code** (never called anywhere in the app).
- Fix (minimal, keeps the only live consumer working):
  - `s8_server.py`: added `"/relay"` to the `sensitive` list (token-gated like `/`, `/jobs`, `/logs`, `/outputs/*`, …).
  - `control_server.py`: `_relay_info()` now sends `X-Auth-Token: <token from the same token.txt>`.
- Verified (original run + this session): `GET /relay` → **401** without token, **200** with token; control panel `/status` shows `relay` populated again (`{"hosts": [...], "port": 8899, "last_error": ""}`). Second-pass localhost test confirmed the same 401/200 behaviour.

## 10. Manga RTL Investigation
- Deployed `_wrap_rtl` iterated **per character** (`for ch in text`) and broke lines at a fixed pixel width — splitting words mid-word for Arabic.
- Side-by-side on S8 with the real Arabic font at 240 px, same sentence:
  - OLD: «السلام عليكم، كيف حا» / «لك؟ أنا بخير والحمد ل» / «له، أتمنى لك يوماً سعي» / «داً» → **3 words split**.
  - NEW: «السلام عليكم، كيف» / «حالك؟ أنا بخير والحمد» / «لله، أتمنى لك يوماً» / «سعيداً» → **0 splits**.
- Over-wide single unwrapped tokens are handled by the existing font-size shrink loop (unchanged). In the repo's newer variant, `_render_block` skips drawing when the text cannot fit at the minimum font size — safe and predictable.

## 11. Manga RTL Fix
- `_wrap_rtl` changed to a **word-safe** loop (`text.split(" ")`), measuring each candidate with `direction="rtl"` — the same structure as the existing `_wrap_ltr`, so both directions now behave identically.
- Applied to **both** the deployed device `doc_translator.py` and the repo `s8/doc_translator.py` (which had the identical char-loop bug). The fix hunks are identical between deployed and repo (verified by diff); the repo file as a whole remains the newer undeployed variant (Section 3).
- Verified:
  - Unit (deployed copy, on-device, real font): word-boundary breaks; Arabic+digits («رقم 42 هنا»), punctuation, mixed Arabic+Latin, and unspaced single-word strings all correct; every wrapped width ≤ max width.
  - **Repo unit verification** (independent, on test host, PIL 11.3.0, raqm=True, NotoNaskhArabic-Regular.ttf): 5 cases including long Arabic, digits, punctuation, mixed Arabic+Latin, pathological single unspaced token — repo `_wrap_rtl` passes word-integrity check for all; the only over-wide line is the pathological single-token overflow, documented as a limitation (repo `_render_block` skips when unfittable).
  - **E2E `/translate-manga`** 3-page ZIP (STEP 8 fixture) → job `done`, ZIP downloaded, OCR of rendered Arabic (tesseract `ara`): all panel lines end at word boundaries — e.g. «الفصل الأول», «أسفل جحر الأرنب, رقم 42.», «قالت الملكة : [] أنا متأكد من أنك مخطئى», «قدم أرنب مارس بعض الشاي لأليس» — no mid-word splits.

## 12. "5 miles" Investigation
- STEP 8 sample: "for one 5 miles." en→ar yielded «جنيه إسترليني واحد» once (pound sterling vs miles).
- Re-tested **today on every live leg**:
  - Google direct: «لواحد 5 أميال.» (and correct results for "5 miles" → «5 أميال», "1 mile" → «1 ميل», "five miles" → «خمسة أميال», "10 miles" → «10 أميال»).
  - MyMemory: «لمسافة 5 أميال.», «ميل واحد (1)», etc. — correct.
  - End-to-end `/translate-batch` via public tunnel: «لواحد 5 أميال.» — correct.
- Bing leg raises (`api_key`), so it cannot have produced the string, and it currently can't run anyway.
- The pipeline has **no unit-handling code**, so there is nothing in-app to fix; adding hardcoded unit conversions would be out of scope/over-reach.
- Verdict: **DOCUMENT ONLY** — transient external-provider anomaly, unreproduced on any live leg since; no code change.

## 13. BrokenPipe / Quick Tunnel Review
- STEP 8 (LOW): child `BrokenPipeError` tracebacks logged on client disconnect.
- Fix: `Handler._send()` now wraps the **entire** response write (status line, headers, body) in `try/except ConnectionError` → `self.close_connection = True`. `ConnectionError` covers `BrokenPipeError`, `ConnectionResetError`, `ConnectionAbortedError` and matches exactly the dead-connection condition; real errors are unaffected. (The SSE writer already had connection-error handling.)
- Verified (original run): **8 RST-abort requests** against `127.0.0.1:8001` (SO_LINGER=0) + 6 abrupt tunnel-side closes → **0** `Traceback`/`BrokenPipe` lines in `server.log` after the fix; earlier cumulative log still shows the historical 8 tracebacks (pre-fix) only.
- Verified (this session): server.log contains **0** `Traceback`/`BrokenPipe` lines since the latest process start (line 18532+). The `s8/control_server.py` `_send()` also carries the same guard (byte-identical to deployed).
- **Quick Tunnel:** unchanged — Cloudflare quick mode, `tunnel_url.txt` rotation, watchdog-managed; no domain/Named Tunnel introduced. **Note:** cloudflared edge connectivity is currently intermittent (tunnel retrying; `curl` returns NXDOMAIN for the registered hostname from the test host) — this is a Cloudflare edge issue, not a server defect; the local `adb forward` path continues to work correctly (Section 20).

## 14. Cleanup Review
Report-only; **no user files were deleted**. Inventory on S8:
- `.s7_mon.sh` (799 B, Sep 13) + `.s7_monitor.log` (1,288,337 B, last write Sep 13 23:19) — STEP 7 monitor helper; no longer running. Recommendation: user may archive/remove once confirmed unused.
- `token.txt.old.bak` (14 B) — rotated-token flag; **kept** (never printed/deleted without explicit authorization).
- Old dev leftovers (Aug 8): `crop_dbg.py`, `crop_ocr.py`, `dbg_manga.py`, `dbg_ocr.py`, `dbg_vert.py`, `run_manga.py`, `test_bing.py`, `test_detect.py`, `test_limits.py`, `test_manga_pipe.py`, `test_providers.py` + sample images/`test_video.mp4`. Recommendation: user may remove.
- `data/raw_en/` — diagnostic JSON files from STEP 8's temporary "RAW-EN" segment dump; server-managed (auto-purged after 24 h) but accumulating; recommendation: disable the diagnostic in a future maintenance pass.
- Server-managed `uploads/`, `outputs/`, `doc_inputs/`, `doc_outputs/` are auto-cleaned hourly (>24 h).

## 15. Media Regression
- **Burn:** `tv1.mp4` + Arabic SRT via `/burn` → job `done`, output downloadable (3,572,189 B), `ffprobe`: **h264 + aac**, duration **24.01 s** (matches baseline; AV streams intact).
- **Manga:** 3-page ZIP via `/translate-manga` → `done`, ZIP downloaded (53,954 B), OCR-verified Arabic rendering (Section 11).
- **Novel txt:** full `alice.txt` (174 KB) en→ar → `done`, output 244,470 B Arabic text, download OK.
- **Novel epub:** `alice_test.epub` → `done`, 3,708 B epub downloaded.
- Server counters updating (translations/segments/burns/downloads/errors/docs all move post-fix).

## 16. Cancel and Failure Regression
- **Cancel:** started a 150 s burn (generated 2 MB / 150 s test clip), polls ran; `DELETE /jobs/<id>` → **200 `{"ok": true}`**; the job is **absent** afterwards (removed from `/jobs` and files cleaned); server stayed healthy.
- **Failure:** `junk.mp4` upload → job reaches **`failed`** with a real ffmpeg error surfaced in the job record (`ffmpeg exit 183 … moov atom not found … Invalid data found when processing input`), `output_url` null; error preserved for app display; the failed job remains visible for the client to delete (expected).

## 17. Security Regression
- No-auth: `GET /jobs`, `/logs`, `/relay`, `/deepl-status`, `/doc-outputs/nope.zip` → **401** (uniform JSON).
- Path traversal: `/doc-outputs/../../token.txt` → **400**; `/outputs/..%2Ftoken.txt`, `/doc-outputs/%2e%2e/token.txt` → **404**.
- Brute-force throttle: rapid bogus tokens → **15×401 then 429** with `Retry-After` (global 30 s window, limit 15) — throttle tripped defensively; a subsequent **valid token → 200** (failures reset) — the control panel and app polling are unaffected by valid traffic.
- Auth remains token-only via `X-Auth-Token` header (no query-string tokens; request lines still logged path-only).

## 18. Android Regression
- Xiaomi SP: `flutter.auth_token` length **24** == current server token (token.txt is 25 B with trailing newline; hashes match); `flutter.server_base_url` length 58 = a **previous** quick-tunnel URL (stale after rotation — expected; the app re-points on the next setup).
- Using the app's stored token against the **current** tunnel URL: `GET /jobs` → **200** (jobs listed) — app auth + API contract intact.
- Live on-device tap-through remains blocked (no INJECT_EVENTS) → evidence via SP + HTTP + logs (Section 26, PENDING).

## 19. Flutter and APK Regression
- `flutter analyze` → **No issues found** (65.8 s).
- `flutter test` → **2/2 passed** (AppTheme dark theme; AppColors constants).
- `flutter build apk --debug` → **success** (1286.1 s; APK 159,999,578 B) from the current sources.
- APK string scan: **0** × `10.0.2.2`, **0** × `192.168.`, **0** hardcoded `trycloudflare`; the only `localhost`/`127.0.0.1` strings are Dart SDK doc-comment text (dart:io/VM-service), not application code; `server_config.dart` default is empty (`defaultValue: ''`).

## 20. S8 Topology and Reliability Regression
- Converged to a single chain after the deploy restarts: `s8_server.py` (pid 23697) + `watchdog.sh` (23698) + `tunnel_watchdog.sh` (23699) + `control_server.py` (22899) — no duplicate watchers (boot-style convergence intact).
- `/health` → `{"status":"ok","uptime_s":…}` healthy at all checks; watchdog log shows clean stop/start waves, no crash loop; counters in `/logs` move as work is processed.
- Tunnel: quick-mode URL rotates (`tunnel_url.txt` re-read before each public test); control panel's `tunnel.url` may briefly lag the actual `tunnel_url.txt` (known watchdog behavior, not a defect). **Current note:** cloudflared (pid 23819) is running but logged repeated edge connection retries ("context canceled" / "control stream encountered a failure while serving") — the registered hostname returns NXDOMAIN from Cloudflare DNS. The local `adb forward tcp:18010 tcp:8001` path remains fully functional; the public quick-tunnel endpoint will recover when Cloudflare edge reconnects (environment issue, not a code defect).
- Termux environment unchanged (ffmpeg 8.1.2 / tesseract 5.5.3 / PIL raqm=True / whisper model preserved).

## 21. Issues Found
1. **FIXED** — `translate_segments` could return `200` with an empty translation (empty slot from provider line-alignment; no validation). Now: per-segment empty validation, one uncached retry, loud 502 otherwise, empty never cached (Sections 5–7).
2. **FIXED** — `GET /relay` exposed LAN host IPs/port/last_error unauthenticated. Now token-gated; the only live consumer (control panel) sends the token (Section 9).
3. **FIXED** — manga Arabic RTL wrap split words mid-word (deployed + repo `doc_translator.py`). Word-safe wrap verified unit + E2E/OCR (Sections 10–11).
4. **FIXED** — `BrokenPipeError` tracebacks on client disconnect (Section 13).
5. **DOCUMENTED** — "5 miles"→«جنيه إسترليني واحد» was a transient external-provider anomaly; no leg reproduces it today; no code change warranted (Section 12).
6. **NEW observation (not a STEP 8 flag)** — Bing leg is currently dead (`deep_translator` demands `api_key`); harmless (raises → cascade continues) but Bing is effectively offline until the provider un-gates the free mode (Section 25).
7. **LOW observation** — STEP 8's temporary RAW-EN diagnostic still writes to `data/raw_en/` on every `/translate-batch`; server-managed but accumulating; recommend disabling in a future maintenance pass.
8. **OPERATIONAL** — the app's stored `server_base_url` goes stale on tunnel rotation until the user re-runs in-app setup; expected Cloudflare quick-mode behaviour, not a code defect.

## 22. Files Modified
- `s8/s8_server.py` **and** deployed `$HOME/s8_server.py` — **byte-identical** (MD5 `c3a2107cfe399b5c164274063f539b50`). Changes: `translate_segments` empty-guard + no-empty-cache; `"/relay"` added to the sensitive list; `_send()` connection-error guard.
- `s8/control_server.py` **and** deployed `$HOME/control_server.py` — **byte-identical** (MD5 `ccf9b3bd9067d1a6d75638aef22fe607`). Change: `_relay_info()` sends `X-Auth-Token`.
- `s8/doc_translator.py` (repo, 21,853 B) — **fix hunk identical to deployed** but the file as a whole remains the newer undeployed variant (112-line delta, 3 hunks: preprocessing, stroke-outline rendering, `_render_block` font-selection). Deployed device `doc_translator.py` is the older 19,546 B copy with the identical word-safe `_wrap_rtl`.
- No application (Flutter) code modified in STEP 9; no protected files touched.

## 23. Temporary Artifacts
- Test host: `/tmp/step9/{dev,lab}/` (pulled deployed sources, probe/fixture/regression scripts, outputs: `manga_out/`, `v1_burned_step9.mp4`, `long150.mp4`, `xiaomi_sp.xml` redacted view). `/tmp/step9/empty_guard_harness.py`, `/tmp/step9/repo_wrap_verify.py`, `/tmp/step9/r*.json`, `/tmp/step9/long.json` (session verification scripts/outputs).
- Device: `$HOME/step9lab/` — session test scripts **removed** at close; **backups retained** in `step9lab/backups/` (`backup_s8_server_20260914_*.py`, `backup_doc_translator.py`) as restore points; `step9lab/ocr/` holds the manga OCR inputs.
- Server-managed outputs from regression runs (burns, doc outputs, RAW-EN JSON) auto-purge after 24 h; the failed-junk job remains in `/jobs` (expected, client-deletable).

## 24. Git Status
Unchanged working-tree policy (no commits/pushes per rules). After STEP 9:
- **Modified** (pre-existing STEP 7/8): `.gitignore`, `app/lib/config/server_config.dart`, `app/lib/main.dart`, `app/lib/providers/providers.dart`, `app/lib/screens/doc_screen.dart`, `app/lib/screens/home_screen.dart`, `app/lib/services/api_service.dart`, `app/test/widget_test.dart`, `s8/oracle_setup.sh`.
- **Modified (this step):** `s8/s8_server.py` (deployed == repo, hash-verified), `s8/control_server.py` (deployed == repo, hash-verified), `s8/doc_translator.py` (fix hunk identical to deployed; file differs due to newer undeployed variant, Section 3/22).
- **Untracked:** STEP6 reports, `STEP7_RELIABILITY_REPORT.md`, `STEP8_MEDIA_QUALITY_REPORT.md`, `STEP9_FIX_STABILIZATION_REPORT.md`, `app/lib/screens/setup_screen.dart`.

## 25. Known Limitations
- The exact live instance of the transient empty-translation window was not reproduced in real time (it self-recovered); its reachable semantics were replicated and the entire class was eliminated (Section 6).
- Live on-device app tap-through cannot be executed (no INJECT_EVENTS) — Android evidence is SP + HTTP + logs.
- Bing leg unusable until `deep_translator`/provider un-gates free mode (or an API key is provided).
- App `fetchRelay()` (`api_service.dart`) is dead code and was intentionally left unmodified; if ever revived it will need the auth header now that `/relay` is gated.
- Manga RTL wrap for a single unspaced token longer than the box relies on the existing font-shrink/skip fallback (word-safe wrap cannot subdivide an unspaced token; the repo variant safely skips rendering when unfittable).
- Quick-tunnel URL rotation requires an app re-setup to refresh `server_base_url`.
- Cloudflare quick-tunnel edge connectivity is currently intermittent (tunnel retrying; DNS NXDOMAIN from some resolvers) — expected to resolve without intervention; the local server path remains fully functional.

## 26. Pending Tests
- Live on-device app tap-through of the full flows (permission-limited; not executable in this environment).
- Raw vertical (jpn/kor/chi) manga fixture — no fixture available; vertical block detection/rendering unverified until one exists.
- Bing leg re-verification once the provider un-gates free mode.
- Long-run soak of the new empty-translation guard under a sustained multi-provider outage (verified in-process / fixture-based only, not under a real ≥minutes outage).

## 27. Final Verdict
**PASS — WITH LIMITATIONS**

All five STEP 8 flagged issues were addressed: the empty-translation path is eliminated (validation + one retry + loud 502, no empty caching), `/relay` is token-gated while its only live consumer (the control panel) still works, manga Arabic RTL wrapping is word-safe (unit + OCR/E2E verified, second independent PIL/raqm host test confirmed) on both the deployed and repo copies, and BrokenPipe disconnect noise is suppressed (zero post-restart Traceback/Confirmed by second session log inspection). Translation (14 public-tunnel + 13 adb-forward localhost, zero empties, cache path confirmed), provider fallback (incl. simulated Google outage), media (burn/manga/txt/epub), cancel & failure, security (401/429/throttle/traversal), Android (SP token + HTTP handshake), Flutter & APK (analyze/test/build/strings), and S8 topology & reliability regressions all pass. Repo `s8_server.py` and `s8/control_server.py` are byte-identical to deployed; repo `s8/doc_translator.py` is a newer undeployed variant whose fix hunk matches deployed. Remaining limitations are environmental or provider-side (live UI tap injection, vertical-manga fixture, dead Bing leg, tunnel-rotation app re-setup, intermittent cloudflared edge connectivity), none of which are attributable code defects within this step's scope; those items are tracked as PENDING.
