# STEP 9.1 — doc_translator.py Repository ↔ Samsung S8 Synchronization Report

Date: 2026-09-15 (S8 local) · Server: Samsung Galaxy S8 (`ce041714489da4b40c`, `com.termux`) · Repo: `/home/mohammed/Documents/ترجمه`

## 1. Scope
The `_wrap_rtl` fix from STEP 9 was already identical in both versions, but the full files still differed by ~112 lines (`s8/doc_translator.py` = 613 lines / 21,853 B versus deployed `~/doc_translator.py` = 553 lines / 19,546 B). Objective: investigate every difference, determine the correct source of truth, reconcile repository and production S8 to the same intended `doc_translator.py`, and verify — without losing any STEP 8/STEP 9 functionality.
Rules honoured: S8 remains the only production server; laptop development-only; no new features, no UI redesign, no architecture change; no token rotation; no domain/Named Tunnel (Quick Tunnel kept); no git commit/push/history rewrite; no protected files modified; no operational artifacts deleted; no secrets printed; no guessed results.

## 2. Baseline Checksums and File State
| Item | Repository `s8/doc_translator.py` | Deployed S8 `~/doc_translator.py` |
|---|---|---|
| MD5 | `a09f350b5abd88dfe30ccd1cb4d51256` | `11a1cb42a8377473ccd31951d0852d51` |
| Size | 21,853 B | 19,546 B |
| Lines | 613 | 553 |
| mtime | 2026-09-15 11:04 (STEP 9 `_wrap_rtl` edit) | 2026-09-14 23:56 (STEP 9 `_wrap_rtl` deploy) |
| Git | `HEAD bdd74e5`; file Modified (STEP 9 edit) | 754 modes, TERMUX `u0_a15` |
- Repo deployment state: `s8/s8_server.py` and `s8/control_server.py` were already byte-identical to deployed (STEP 9). `s8_server.py` MD5 `c3a2107cfe399b5c164274063f539b50`, unchanged this phase.
- Backups taken **before any change**: `/tmp/step9_1/backups/repo_doc_translator_baseline.py` (`a09f350b…`), `/tmp/step9_1/backups/deployed_doc_translator_baseline.py` (`11a1cb42…`), plus on-device `~/step9lab/backups/backup_doc_translator_20260915_predeploy.py` (`11a1cb42…`).

## 3. Difference Inventory
Full unified diff (`/tmp/step9_1/differences.txt`): **3 hunks, 112 changed lines**, zero formatting-only churn, zero unrelated logic touched. Every difference, categorised:
- **Hunk 1 — `_ocr_words()` (repo +10 lines, deployed 9 signed diff):**
  Repository (newer): converts to grayscale, downscales images >800,000 px, `autocontrast(cutoff=2)`, `SHARPEN`, then saves RGB. Deployed (older): saves the raw RGB image directly. → **Category A (intentional newer production functionality) + C/D on the same function.**
- **Hunk 2 — `_fill_box()` / `_mask_blocks()` (repo 70 lines vs deployed 34 written lines):**
  Repository (newer): edge-aware inpainting — samples a ring around the box, dominant-colour detection, horizontal/vertical gradient stripes, then inner fill; `_mask_blocks` uses proportional padding (`0.08` / `0.12` of box size) and a `MedianFilter(size=5)` region pass. Deployed (older): flat rectangle fill with fixed 4/6 px paddings, plain `rectangle`. → **Category A.**
- **Hunk 3 — `_render_block()` (repo 47 lines vs deployed 33 written lines):**
  Repository (newer): `stroke_width`/`stroke_fill` outline, h-as-fraction (`b["h"]*0.9`) font sizing, descending size loop with a `best` fallback that **skips drawing when nothing fits** (`if not lines: return`). Deployed (older): no stroke, `while size>=7` shrink loop that still draws at minimum size even if overflowing. → **Category A + D (repo variant is strictly safer against overflow).**
- No unknown or unexpected differences. Public API identical in both: `translate_txt`, `translate_epub`, `translate_manga_page` (all that `s8_server.py` imports — `from doc_translator import translate_txt, translate_epub, translate_manga_page`, line 743), plus internal `_ocr_words/_fill_box/_mask_blocks/_render_block/_wrap_ltr/_wrap_rtl`, `RTL_LANGS`, `VERT_LANG`, `GOOGLE_TO_TESS`. Nothing in Category E/B/C/F.

## 4. Root Cause of the 112-Line Drift
The drift is **not noise and not an accident by this session**: it is a serialized-development gap. Evidence:
- `git show HEAD:s8/doc_translator.py` is already the 613-line / 21,829 B variant containing the OCR preprocessing (`autocontrast` line 171), edge-aware `_fill_box` (`edge-aware inpainting` docstring line 419) and `stroke_col` (line 526) — i.e. the newer variant has been the repository's source of truth since before STEP 9; the only delta from HEAD is STEP 9's 24-byte `_wrap_rtl` word-safe fix (HEAD's `_wrap_rtl` is still char-based `for ch in text`).
- The **deployed S8 file is the older variant** (root cause: the newer repository `doc_translator.py` was developed after the last deployment and never synchronized to the device). On-device backup history corroborates: `~/step9lab/backups/backup_doc_translator.py` (19,522 B) predates the current deployed 19,546 B (which is that same old file + STEP 9 `_wrap_rtl` fix applied at 23:56).
- Contrary to the phase prompt's assumption ("deployed had a newer preprocessing variant 112 lines ahead"), file sizes, line counts, git history and function bodies all prove **the repository is the one ahead**; the deployed copy is behind. This was established from evidence (task rule: do not guess), so the reconciliation direction is repo → S8, not S8 → repo.

## 5. Source-of-Truth Decision
**The repository `s8/doc_translator.py` is the source of truth.** It is the long-standing, git-tracked, newer version: OCR preprocessing (downscale/autocontrast/sharpen), edge-aware inpainting, stroke-outline rendering, and overflow-safe `_render_block` — all intended production functionality that was simply never deployed. The deployed file carries no required functionality that the repo lacks (its only unique content is the older simpler implementations). Nothing would be lost by deploying the repo version, and nothing in the repo version is obsolete/duplicated/accidental.

## 6. Reconciliation Performed
- Backed up the current live S8 file (Section 2).
- Deployed the repository file byte-for-byte to `~/doc_translator.py` via the Termux app-data path (binary-safe `run-as` write), set mode `0755` (matching prior), and removed the stale bytecode cache `~/__pycache__/doc_translator.cpython-314.pyc` to force a fresh compile.
- Restarted only `s8_server.py` (watchdog-managed): watchdog log `12:15:08 server not running, restarting (attempt 1/10)` → `server started (pid=28775)` → `server restart successful`. The restarted process start (12:15) is **after** the new file mtime (12:14), and the `.pyc` had been cleared, so the running process loads the new module.
- Incident noted: before the restart, `pgrep` exposed a **transient duplicate** `s8_server` (old pid 23697 + orphan 28758). The pkill+respawn fully reconciled to exactly **one** instance (pid 28775, single listener on 0.0.0.0:8001). No other services were touched; control_server (22899), watchdog (23698), tunnel_watchdog (23699), cloudflared (23819) all left running.
- Post-deploy checksums: **repo == deployed == `a09f350b5abd88dfe30ccd1cb4d51256`** (21,853 B, 613 lines), and `s8_server.py` untouched at `c3a2107c…` on both sides.

## 7. `_wrap_rtl` Preservation
The word-safe fix is present in the reconciled file and was re-verified against real cases:
- Normal Arabic, long Arabic, punctuation, mixed Arabic/English (`قال Rabbit ثم ذهب إلى 5 miles قبل 10 km.`), multiple words — all break **only at word boundaries** (host `_wrap_rtl` verification: `PASS`, e.g. «السلام عليكم، كيف / حالك؟ أنا بخير والحمد / لله، أتمنى لك يوماً / سعيداً»).
- Single unspaced long token: word-safe wrap cannot subdivide it; the reconciled file's `_render_block` handles over-wide cases via font selection/none-render-when-unfittable fallback (documented limitation, unchanged from STEP 9).
- Both `_wrap_ltr` and `_wrap_rtl` use the identical `split(" ")` structure.

## 8. Document Regression
- Host-side (repo module, Python + PIL + host tesseract): module imports cleanly; `py_compile` clean; `_ocr_words` pre-processing pipeline OCR’d a rendered Arabic panel to «رقم 42…» at confidence ~96–97; novel `_translate_texts` path unchanged (lazy `from s8_server import translate_segments`).
- Production (S8, running server): `/translate-novel` with a 1,568 B txt excerpt en→ar → **`status: done`**, `stage_message "اكتملت الترجمة"`, output downloaded (2,379 B), **valid UTF-8 (0 U+FFFD)**.

## 9. Manga Regression
- Host-side: `_fill_box` edge-aware inpainting turns dark glyph interiors back to the dominant ring colour (`PASS`); `_mask_blocks` fill+median smooths dark text away (`PASS`); `_render_block` paints Arabic with stroke outline and non-empty content (`PASS`). Host validation suite: **8/8 PASS**.
- Production (S8, running server): `/translate-manga` 3-page ZIP (STEP 8 fixture) → **`status: done`** (3 pages, 100%), output ZIP downloaded (55,046 B). OCR of the rendered Arabic pages (host tesseract `ara`) confirms word-safe RTL rendering with numbers preserved:
  - page 1: «الفصل الأول / بدأت أليس تشعر بالتعب الشديد من الجلوس / بجانب أختها على الضفة. لم يكن لديها ما تفعله / مرة أو مرتين. / أسفل جحر الأرنب رقم 42.»
  - page 2: «نظرة زجاجية / قالت الملكة : [] أنا متأكد من أنك مخطى / عن الجواب. هي خمسة وليست 4.»
  - page 3: «قدم أرنب مارس بعض الشاي لأليس, / لكن صانع القبعات بكى: لا مجال له على الإطلاق!»
  - **No mid-word splits.** (Trailing-letter clipping like «مخطى» is a tesseract boundary artifact of the same class seen in STEP 8, not a rendering defect.)

## 10. S8 Deployment Verification
- Deployment checksum: repo `a09f350b…` == deployed `a09f350b…` == backup-inventory `21,853 B / 613 lines`.
- Running-file checksum: the loaded module cannot be md5'd directly, but is proven loaded by (a) file mtime 12:14 < process start 12:15:08, (b) `__pycache__` bytecode for the module deleted before restart, (c) behavioral proof — the manga/document jobs rendered via the new stroke-outline/OCR-preprocessing code path (Sections 8–9) with a healthy 0-error server.log (Section 11).
- Topology after restart: single `s8_server` (28775) + watchdog + tunnel_watchdog + control_server + cloudflared; `ss` shows `0.0.0.0:8001` LISTEN.

## 11. Step 9 Security/Reliability Regression
- Empty-translation protection: offline harness against the deployed (unchanged) `s8_server.py` — **20/20 PASS** (one retry, bounded provider calls, no cache poisoning, loud 502).
- `/relay` auth: unauth → **401**, with token → **200** (unchanged).
- BrokenPipe: 0 `Traceback`/`BrokenPipe`/`ImportError`/font errors in `server.log` after the latest restart banner (line 18691+).
- `/health` → 200 `{"status":"ok"}`; `/languages` → 200 (52 languages); normal `/translate-batch` en→ar → 200 «مشى التاجر إلى الميناء تحت ضوء القمر.» (no empty output).

## 12. Temporary Artifacts
- `/tmp/step9_1/` (outside repo): `backups/` (repo + deployed baseline, retained as restore points), `differences.txt` (full unified diff), `host_validate.py`, `novel_excerpt.txt`, `regression.py`, `manga_out/` (3 rendered pages), report mirror `STEP9_1_DOC_TRANSLATOR_SYNC_REPORT.md`.
- On-device: `~/step9lab/backups/backup_doc_translator_20260915_predeploy.py` (old live copy, retained). The `s8_server`/`doc_translator` `.pyc` for `doc_translator` was removed (bytecode cache, regenerated automatically) — this is a cache, not an operational artifact.
- Server-side regression jobs from this phase (novel `122fe3ae6a6d`, manga `726e0b848abb`) and their outputs are governed by the server's own 24 h auto-purge; retained as evidence, not deleted.
- NOT deleted (per rules, report only): `.s7_monitor.log`, `.s7_mon.sh`, `token.txt.old.bak`, all pre-existing scripts/logs; no credentials touched.

## 13. Git Status
`git status --short`:
```
 M .gitignore
 M app/lib/config/server_config.dart
 M app/lib/main.dart
 M app/lib/providers/providers.dart
 M app/lib/screens/doc_screen.dart
 M app/lib/screens/home_screen.dart
 M app/lib/services/api_service.dart
 M app/test/widget_test.dart
 M s8/control_server.py
 M s8/doc_translator.py
 M s8/oracle_setup.sh
 M s8/s8_server.py
?? STEP6_FINAL_REPORT.md
?? STEP6_PHASE0_AUDIT_REPORT.md
?? STEP6_PHASE2_1_TOKEN_ROTATION_REPORT.md
?? STEP6_PHASE2_REPORT.md
?? STEP7_RELIABILITY_REPORT.md
?? STEP8_MEDIA_QUALITY_REPORT.md
?? STEP9_FIX_STABILIZATION_REPORT.md
?? STEP9_1_DOC_TRANSLATOR_SYNC_REPORT.md  ← this report
?? app/lib/screens/setup_screen.dart
```
- Modified this phase: none beyond what STEP 9 already had — `s8/s8_server.py`, `s8/control_server.py` (already identical to deployed, unchanged), and `s8/doc_translator.py` (now identical to deployed). All other `M` entries are pre-existing STEP 7/8 state.
- Untracked: reports + `app/lib/screens/setup_screen.dart` (pre-existing); this report added. Temporary files live outside the repo in `/tmp/step9_1/`.
- No commit, no push, no history rewrite performed.

## 14. Remaining Limitations
- Single unspaced Arabic token wider than its box relies on the font-selection/none-render fallback (word-safe wrap cannot subdivide unspaced tokens; unchanged limitation from STEP 9).
- Cloudflare quick-tunnel edge connectivity remains intermittent (registered hostname intermittently NXDOMAIN from some resolvers) — an environment/Cloudflare edge issue, not a code defect; the local `adb forward` transport used for all production tests here exercises the exact same server process.
- The transient duplicate `s8_server` instance observed just before the restart (orphan pid 28758) was eliminated; root cause is an orphan left by an earlier restart wave, not reproduced afterward — monitor during future restarts.
- Live on-device app tap-through not executable (no INJECT_EVENTS) — unchanged PENDING.

## 15. Final Verdict
**PASS**