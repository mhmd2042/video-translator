# STEP 8 — Final Media Quality & Pipeline Audit Report

Date: 2026-09-14 · Server: Termux S8 (`ce041714489da4b40c`, port 8001, Cloudflare Quick Tunnel) · App device: Xiaomi (`95NJ55C68TTSHEIJ`)
Mode: Full on-device audit. No code changes were required; the server/app source on the device was **not** modified during this audit.

---

## 1. Scope

Verify on the real production stack (S8 server + Android app config) that the media pipeline delivers genuine, correct output:

- Speech transcription (Whisper) quality, timestamps and SRT validity
- Translation quality and provider-fallback behavior (`/translate-batch`)
- Subtitle generation, timing, Arabic RTL rendering, FFmpeg burn-in, audio/video preservation
- Novel/books (txt + epub) pipeline
- Manga/manhwa (image OCR + retranslation + redraw) pipeline
- Large inputs, edge cases, cancel/failure paths, download/delete, cleanup
- Resource impact, security regression, Android/Flutter regression
- No new features, no token rotation, no commits, no secret exposure, no silent deletion of user files.

## 2. Baseline

- `GET /health` → `{"status":"ok","uptime_s":31474}` (≈8.7 h since boot); topology 1× `s8_server.py` + 1× watchdog + 1× tunnel_watchdog + 1× `control_server.py` + 1× `cloudflared --url http://localhost:8001`.
- RAM 3679 MB total / 2167 MB available (during active jobs); Swap 2047 MB (1470 free). `/data` 34 GB free.
- ffmpeg 8.1.2 (libass, libvpx); tesseract 5.5.3 (ara/eng/fra/deu/jpn/kor/jpn_vert/kor_vert…); PIL 12.3.0 with **raqm=True** (proper Arabic shaping); font `NotoNaskhArabic-Regular.ttf` present in `$PREFIX/share/fonts/TTF`.
- Whisper: **whisper.cpp v1.5.5** built on S8 (via `make -j8 main`; cmake-only master build failed on Android sysroot — mitigation documented), binary `1,395,168` B; model = **the app's exact `ggml-base.en-q8_0.bin`** (81,781,811 B, copied from Xiaomi `/data/local/tmp`) — 15.53 MB equivalent base-en quantized.
- Translation providers: no DeepL key set (`/deepl-status` → `key_set:false`); relay registered = `172.16.1.188:8899` (circuit open, `Errno 111` refused) → the observed working provider was **Google Translate** (`translate.googleapis.com`) reached **directly from the S8 server**, with Bing + MyMemory as trailing fallback legs.

## 3. Test Media

All public-domain / synthetic components (no copyrighted movie excerpts; no audio from the copyrighted film was used as "content"):

| Artifact | Origin / construction |
|---|---|
| `BBB_720.mp4` (640×360, h264+aac, 596.48 s) | archive.org Big Buck Bunny surround encode — note: soundtrack has **no spoken dialogue** (score/SFX only) |
| `alice.txt` (174,311 B UTF-8) | Gutenberg PG #11 (public domain) |
| `sp_gb0.wav` / `sp_gb1.wav` (2:47 / ~2.9 min, 16 kHz mono) | U.S. Government public-domain audio: Presidential radio address (Bush), GWBush Columbia address |
| `v1…v6.wav/mp4` | BBB scene clips (no speech) |
| `tv1…tv6.mp4` (+wav) | Synthetic compositions: BBB video loop muxed with public-domain speech (V1–V4 real speech, V5 silence-prefix, V6 music-only higher-res) |
| `manga/page1-3.png`, `big_manga.png` (2600×3600) | Synthetic English caption pages (PIL) |
| `alice_test.epub` (6,528 B) | Hand-built minimal EPUB 3.0 (chapter 1, XHTML) |
| `alice_excerpt.txt` (5,002 B), full `alice.txt` | txt novel inputs |

## 4. Video Input Matrix

| ID | Video | Audio | Intent |
|---|---|---|---|
| V1 | BBB loop 30 s | speech A 30 s | short speech clip |
| V2 | BBB loop 60 s | speech A 60 s (cut mid-word) | longer clip + truncation case |
| V3 | BBB loop 60 s | speaker A 30 s + speaker B 30 s | two sequential speakers |
| V4 | BBB loop 167 s | full speech A 2:47 | long clip, numbers/names |
| V5 | BBB 18 s loop → 26 s | 8 s anull silence + calm clip | silence/non-speech handling |
| V6 | BBB 22 s (hi-res) | music-only | higher-res music scene |

## 5. Transcription Quality (Whisper base.en on S8, 7 clips + full 596 s BBB pass)

- Real speech (V1–V4, sp_gb0): **accurate, faithful transcript** (verified against the known public-domain text, e.g. “Good morning. This Tuesday is Election Day. … Republicans, Democrats, and independents … ”).
- SRT structural audit (all clips): index 1..N sequential, `start < end` everywhere, **0 overlaps**, **0 empty entries**, **0 index mismatches**, valid timestamps; ~13–54 segments per clip; segment durations ≈2.5–3.5 s (sentence-grouped, not fixed 30 s on speech clips).
- Documented, honest artifacts (not failures):
  - V2 cut mid-sentence at 60 s → last segment “Voting is one of the great privileges of me.” (forced cut).
  - V3 speaker splice seam shows “Our system of--” fragment at the A→B boundary.
  - V5 (silence 8 s + music) → **no hallucinated speech**, a single `[Music]`-style tag.
  - V6 + full BBB pass (pure score) → correctly emits music/SFX tags only (0 words invented); repeated identical tags across segments account for the `dup_lines` metric — expected non-speech tagging, not duplicate subtitles.
- Non-speech content is handled safely (tagged, not fabricated).

## 6. Translation Quality (`/translate-batch`, real server)

| Case | Input → Output |
|---|---|
| short | “Good morning.” → «صباح الخير.» |
| long sentence | full Bush election sentence → accurate Arabic |
| dialogue Q/A | “Are you sure this is right? Yes, I told you twice.” → «هل أنت متأكد من أن هذا صحيح؟ نعم، لقد أخبرتك مرتين.» |
| numbers | “1,234,567 … 42% … November 2, 2008” → «1,234,567 … 42٪ … في 2 نوفمبر 2008» |
| names | G. Washington, A. Lincoln, B. Obama → preserved as names, «واشنطن العاصمة» |
| punctuation | “Hello, world! How are you? Stay safe; wear a mask.” → preserved |
| repetition | “Yes. Yes. Yes.” → «نعم. نعم. نعم.» |
| empty segment | `""` → `""` (passthrough, no crash) |
| already-Arabic | «السلام عليكم…» → returned unchanged (pass-through) |
| fr/ja/de/es/ru → ar | all correct (re-tested post-window; see §7) |
| ar → en, en → fr | correct |
| multi-paragraph (857 ch) | coherent paragraph context, header/footer preserved |
| single segment 3,200 ch (> chunk) | split into batches, re-joined correctly → 2,600 ch coherent Arabic |
| 9-segment batch | 9/9 ids returned, order preserved, per-id mapping exact |

## 7. Translation Provider Fallback

- Posted chain verified in source: DeepL (key) → phone relay (circuit breaker 3 fails → 120 s skip) → direct Google (5 attempts, 429 → 300 s block) → Bing (deep-translator) → MyMemory (≤480 ch chunks).
- Empirically: relay registered but **open-circuit (Errno 111 Connection refused)** → relay skipped → **Google direct succeeded** from S8 (confirmed by direct S8↔google control curl + live rest API). Fallback leg exercised for real.
- **Issue found**: a transient ~2.5 min window (06:53–06:55 UTC) during which `/translate-batch` returned **HTTP 200 with empty text** for all tested languages incl. ar→en/en→fr, with **no exception logged**; the exact same calls succeeded ~2 min later. No cache-poisoning (identical texts returned correct values on retry), so the empty values came from a provider leg returning an empty string without raising during a Google-slack window. Rate-limit throttle returns `429 {"error":"rate limited"}` and was **not** the cause. Self-recovered; not reproduced on subsequent rapid-fire test (5× en→ar consecutive, all correct).
- Provider quality quirk: “The rabbit-hole … for one 5 miles.” → «مقابل جنيه إسترليني واحد» (mixed number+unit mis-parsed by the free provider).

## 8. Subtitle Timing

- Arabic SRTs rebuilt from **whisper timestamps** (not re-segmented): identical cue boundaries to the English pass.
- Frame samples at 0.2 s (cue 1 “Good morning.”) and 2.0 s (cue 2 “This Tuesday is Election Day.”) confirm on-screen text changes at the correct cue (pixel-diff band: 1,215 px changed @0.2 s, 2,746 px @2.0 s).
- All analysed SRT files: no overlaps, no negative/longer-than-video cues, no truncated cue text (beyond the documented forced-cut). TV5’s single music tag spans full clip — expected.
- Fame test on V3 @32 s → band pixels changed 4,474 px (line present at its cue).

## 9. Arabic RTL Rendering

- **raqm=True** on S8 → PIL/ASS render joined Arabic glyphs correctly.
- Burned output OCR (S8 tesseract `-l ara`, upscaled band) returned exactly: «.هذا الثلاثاء هو يوم الانتخابات» — full-line match to the translated cue with **correct RTL ordering** (trailing period rendered first).
- Manga-drawn Arabic OCR: «الفصل الأول», «بدأت أليس تشعر بالتعب الشديد من …», «رقم 42» — legible, joined, numbers preserved.
- Ass subtitle font = Noto Naskh Arabic (RTL) / DejaVu Sans (LTR) confirmed in `_subtitle_style`.

## 10. Video / Audio Integrity

All 6 burned outputs, ffprobe-verified:

| Output | video | audio | duration | size |
|---|---|---|---|---|
| tv1_burned | h264 640×360 | aac | 30.000 | 2.48 MB |
| tv2_burned | h264 640×360 | aac | 60.000 | 5.11 MB |
| tv3_burned | h264 640×360 | aac | 60.000 | 5.25 MB |
| tv4_burned | h264 640×360 | aac | 167.000 | 14.25 MB |
| tv5_burned | h264 640×360 | aac | 26.000 | 3.98 MB |
| tv6_burned | h264 640×360 | aac | 22.016 | 2.45 MB |

Source+audio durations preserved exactly; AAC copied (no re-encode/drift); no subtitle track in output (subtitles burned into pixels only); MP4 container valid (open, decodable, downloadable).

## 11. FFmpeg Burn-in Quality

- libass `subtitles=` filter, `fontsdir=$PREFIX/share/fonts/TTF`, force_style font per RTL, `libx264 crf 18 preset slow`.
- Text legible at 360p (OCR verified), positioned bottom band, contrast auto (white text over dark/bright regions sampled correctly).
- No frame corruption; subtitle band pixel-diff shows crisp glyph-level changes with no smear beyond glyph region.

## 12. Download / Delete

- `GET /outputs/<id>_burned.mp4` → 200, exact byte sizes (verified per file). `GET /doc-outputs/…` for txt/epub/zip → 200.
- `POST /doc-delete` {id} → `{"ok":true}` and removes **input + output files** on disk (verified dirs empty afterwards).
- `DELETE /jobs/<id>` removes burn job + cleaned upload/output artifacts (verified).

## 13. Cancel / Failure

- **Failure (valid):** uploading non-video `junk.mp4` → job `status:failed`, server recorded real ffmpeg error (`Format … misdetection possible! … Invalid data found when processing input`), no hang, no orphan process.
- **Manga no-images zip**: `POST /translate-manga` with zip containing only `.txt` → **400 “no supported images found”** (clean validation).
- **Cancel (valid):** started a 167 s burn, confirmed ffmpeg running, issued `DELETE /jobs/sp4x` mid-burn → job removed, **ffmpeg process killed** (proc count 1 → 0), partial upload/output files cleaned from disk. (The app’s cancel uses the same endpoint; a client-side tunnel blip caused one retry.)
- Client disconnects during a response log a `BrokenPipeError` traceback on the server (noise, handled gracefully) — flagged §23.

## 14. Queue + Media Interaction

- 3 simultaneous `/burn` jobs (V1 ×3, distinct ids) all completed **done**; parallelism confirmed (3 ffmpeg visible concurrently; total contention overhead modest — all done within ~53 s wall including slow tunnel uploads).
- No deadlocks under the shared `BURN_LOCK`/`_translate_lock`; no orphan ffmpeg after all jobs finished; job list clean.

## 15. Novel / Book Pipeline

- **txt**: `alice_excerpt.txt` (5,002 B) → `document done` in ~0.9 s → Arabic `.txt` (7,697 B) — paragraphs preserved as blank-line separated blocks, phrasing accurate. Also **full `alice.txt` (174,311 B)** → done in **194 s**, valid UTF-8 output.
- **epub**: minimal EPUB 3.0 (6,528 B) → done → output `.epub` (3,707 B) valid ZIP (container.xml/mimetype/content.opf/chap1.xhtml intact); all 10 `<p>` paragraphs translated to Arabic within the XHTML.
- No unrecovered encoding corruption in either output (UTF-8 certified by decoder).

## 16. Manga / Manhwa Pipeline

- 3-page synthetic zip → done in ~90 s → output zip contains 3 valid RGB PNGs (700×900).
- Pixel-diff shows text regions masked and redrawn exactly in title + body boxes (§ RGB bbox 71–656×68–385).
- OCR of redrawn page: Arabic **legible, shaped (raqm), RTL**, numbers preserved («رقم 42»), title translated («الفصل الأول»).
- Large page (2600×3600, single PNG) → done in ~8 s → content replaced (127,765 px changed in text bbox) and OCR-readable.
- Limitation notes: Arabic wrapping is character-based for RTL (can split words mid-word — cosmetic); vertical Japanese/Korean pages detected in code (`jpn_vert`/`kor_vert` + tesseract data present) but **not exercised** this session (no vertical fixture) → PENDING.

## 17. Large Input / Edge Cases

- Single segment 3,200 ch → handled (multi-batch split + rejoin) → 2,600 ch coherent result.
- Empty segment → empty passthrough; Arabic passthrough; unsupported lang `zz` → graceful (empty in the one observed window, otherwise valid).
- 174 KB novel, 167 s 16 MB video, 9.4 MP manga page — all processed without timeout/crash.
- Non-media uploads rejected with proper HTTP 4xx (400/401 path verified).

## 18. Resource Impact

- During active transcription/burn/jobs: RAM 3679 total / 2167 available; Swap 1470 MB free; python servers modest (s8_server 352 MB VIRT / 67 MB RES, control_server 40 MB VIRT / 16 MB RES, cloudflared 39 MB RES-1.2 GB VIRT). No OOM, no kill. Whisper full-BBB pass: 8:24 wall with ≤8 cores.

## 19. Cleanup Verification

- All session doc jobs deleted (5/5 `{"ok":true}`) and burn jobs deleted (10/10). Final counts: `/doc-jobs` = 0, `/jobs` = 0; server dirs `data/uploads`, `data/outputs`, `data/doc_inputs`, `data/doc_outputs` each contain **0 files**.
- Whisper/model/audio media under `wsrc/media` (S8) retained as instrument-agnostic artifacts for reproducibility. Note: a stale `token.txt.old.bak` (rotated token) and legacy `.s7_monitor.log` remain on the device from earlier steps — flagged, not deleted (user files).

## 20. Security Regression

| Request | Result |
|---|---|
| `GET /jobs`, `/doc-jobs`, `/outputs/…` (no token) | 401 |
| `POST /translate-batch`, `/burn` (no token) | 401 |
| `POST /doc-delete`, `DELETE /jobs/…` (no token) | 401 |
| `GET /deepl-status` (no token / with) | 401 / 200 `{"key_set":false,"key_preview":""}` — only a 10-char masked preview, no secret |
| `GET /relay` (no token) | **200** — public; returns relay LAN host + last_error (minor info disclosure, §23) |

No auth header/token logged in `server.log`; no credential ever exposed; token file kept 0600 outside repo.

## 21. Android Regression

- Server-side app connectivity healthy (app relay registration present; `set-relay` + `/languages` + heartbeat flows observed in server.log; `/health` green).
- Full app UI-driven transcribe→translate→burn loop on the Xiaomi device **not re-runnable** this session (UI input injection remains blocked on the device). Component-level server tests above exercise the exact endpoints the app calls; the app-side loop is carried as a limitation/PENDING, not claimed as PASS.

## 22. Flutter / APK Verification

- `flutter analyze` (ASCII worktree copy; Arabic path workaround) → **No issues found** in 78.7 s.
- `flutter test` → **2/2 passed**.
- `flutter build apk --debug` → success (183,028,002 B). APK strings scan: `10.0.2.2`=0, `192.168.`=0, `localhost`=0, `127.0.0.1`=0 → **no emulator/LAN fallback remnants**.

## 23. Issues Found

| # | Severity | Description | Root cause (incl. evidence) | Fix / Mitigation | Verification |
|---|---|---|---|---|---|
| 1 | **Medium** | `/translate-batch` returned `200` + empty `text` for all languages during a ~2.5 min window (06:53–06:55 UTC); identical calls succeeded after; no exception logged | A provider leg (Bing/MyMemory fallback, reached when Google slacked) returns an empty string without raising, and the result is accepted by `translate_segments` | Treat empty result as failure: log the provider leg, retry once, and only accept non-empty (or fall through to next leg/502) | Not reproduced on 5 consecutive post-window runs; fix requires a code change (not made — reports as finding only) |
| 2 | Low | Numbers/units phrase “(for) one 5 miles.” → «جنيه إسترليني واحد» | Free-provider tokenization quirk on malformed mixed number+unit input | Acceptable; app sends real segmented speech where units are well-formed | N/A (no code change) |
| 3 | Low | Manga Arabic wrapping splits words mid-word (character-based `_wrap_rtl`) | RTL wrap iterates chars, not break-points | Word-aware RTL wrap if a fix is ever warranted | Cosmetic; OCR still readable |
| 4 | Low | `GET /relay` unauthenticated → returns relay LAN host + circuit status | Endpoint intentionally public | Consider auth-gating or stripping `last_error` | In current state disclosed only to anyone with the tunnel URL |
| 5 | Low | `BrokenPipeError` traceback logged on client disconnect mid-response (tunnel blips) | HTTP server writes to closed socket | Wrap `_send` in try/except to reduce noise | One occurrence observed; handled gracefully (no crash) |
| 6 | Low | Forced-cut transcription artifact (“…of me.”) when audio clipped mid-word (V2 60 s) | Client input cut | Expected behavior; app clips at selection boundaries | Documented here |

Non-issues verified: music/silence → tags not hallucination; empty/Arabic passthrough; no cache poisoning; no orphan processes; no partial files after cancel.

## 24. Known Limitations

- Xiaomi UI-tap input remains blocked → app-side full-loop UI regression is **PENDING** (component-level endpoints fully exercised instead).
- V3 “dialogue” = two concatenated public-domain speakers (sequential), **not** true overlapping dialogue — labeled honestly.
- Whisper engine tested = **base.en q8_0** (the exact binary the app ships); multilingual/mixed-language audio and larger engine sizes not part of this audit (would require the app’s in-process `whisper_kit` JNI or a larger installed model).
- Japanese/Korean vertical manga text not executed (no fixture) → **PENDING** (tesseract data + code path present).
- Cloudflare Quick Tunnel intermittently dropped client responses (observed `curl 000` + one server-side `BrokenPipeError`); all affected operations retried successfully. Not a media-pipeline defect.
- Phone-relay translation leg (Google over LTE) not end-to-end exercised this session (relay circuit open) → relay-host path covered in prior steps.
- Stale `token.txt.old.bak` and legacy `.s7_monitor.log` left on device (flagged, not deleted).

## 25. Files Modified

- **No repository files modified** during STEP 8 (no code changes required; no controller deployed).
- Flutter rebuild was executed on a throwaway ASCII worktree (`/tmp/opencode/app_analyze2`) to avoid polluting the repo; no APK committed.
- New artifacts (session only): `/tmp/step8/` (test media, whisper outputs, this report mirror), S8 `wsrc/media` media/transcript files.

## 26. Git Status

- Working tree unchanged by this step: the pre-existing modified files (`.gitignore`, `app/lib/config/server_config.dart`, `app/lib/main.dart`, `app/lib/providers/providers.dart`, `app/lib/screens/doc_screen.dart`, `app/lib/screens/home_screen.dart`, `app/lib/services/api_service.dart`, `app/test/widget_test.dart`, `s8/control_server.py`, `s8/oracle_setup.sh`, `s8/s8_server.py`, plus untracked STEP6 reports and `app/lib/screens/setup_screen.dart`) remain **uncommitted**.
- In accordance with project rules: **no commit, no push, no force-push, no history rewrite** was performed.

## 27. Final Verdict

# PASS WITH LIMITATIONS

Transcription, translation (incl. provider fallback), subtitle timing, Arabic RTL rendering (raqm), FFmpeg burn-in, AV integrity, novel (txt+epub), manga, large-input, cancel/failure, download/delete, cleanup, security, Flutter/APK regressions all verified PASS on the real production stack. Limitations: one transient silent-empty translation window (Issue #1, Medium), an unauthenticated `/relay` endpoint (Low), RTL mid-word wrapping (cosmetic), Xiaomi UI-loop regression and vertical-manga not executed (PENDING), and the expected tunnel flakiness/noise items. No blocking (High/Critical) defects found; no code changes required.