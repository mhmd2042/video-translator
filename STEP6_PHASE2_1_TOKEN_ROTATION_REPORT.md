# STEP 6 — Phase 2.1 Report: Credential Rotation

Date: 2026-09-13 · Project: Video/Doc translation relay (Android app + S8 on-device server + LAN control panel)

## Verdict

**PASS** — the compromised legacy credential has been rotated, the old value is rejected by every
protected endpoint, the new value is accepted and verified end-to-end on both real devices, the
APK and all logs contain neither value, and `token.txt` is file-protected and ignored by Git.
No commits, no pushes, no history rewrites were performed (mandated).

This step performed **only** credential rotation. Phase 2 hardening and the authentication
architecture were not re-touched; no features were added; Quick Tunnel architecture unchanged.

---

## 1. Token Rotation Result

- New credential generated with Python `secrets` (24 random alphanumeric characters) inside a
  `chmod 600` file and never printed, echoed, or displayed anywhere.
- Effective length verified on-device: **24** characters (file 25 bytes = value + newline).
- SHA-256 prefix verified end-to-end (host file vs on-device file): `0acbdc9b9f2cd17a`.
- Deployed to `/data/data/com.termux/files/home/token.txt`; `stat perms=600` confirmed.
- S8 stack restarted via the existing boot/watchdog chain (no architecture change); new tunnel
  URL captured and pushed to the client.

## 2. Old Credential Status

- STATUS: **REJECTED (rotated out)**.
- The old credential existed in Git history and was therefore treated as compromised and
  revoked. Testing with the old value internally returns `401 Unauthorized` on all protected
  endpoints (title check below).
- Old value no longer stored anywhere active: removed from the app source (Phase 2), absent
  from the rebuilt APK, removed from logs (Phase 2 purge), and the temporary on-device copy of
  the old value used for the rejection test was deleted after the test.
- A live confirmation observed in production: the previously-running app instance still holding
  the old in-memory credential began receiving `401`s the moment the rotated server came up,
  until it was force-stopped and restarted with the new value.

```
Old credential → 401 PASS
```

## 3. New Credential Status

- STATUS: **ACTIVE / ACCEPTED**.
- Accepted (`200`) on: `GET /jobs`, `GET /doc-jobs`, `POST /set-relay` (protected operation),
  over both the device-local (`127.0.0.1:8001`) and public Quick Tunnel paths.
- `POST /login` on the control server accepted the new value (302 → session).
- Not present in the APK, not present in any log, `token.txt` perms `600`.

## 4. Server (S8) Verification

- `token.txt` updated, `chmod 600`, 25 bytes, SHA-256 prefix `0acbdc9b9f2cd17a` (matches host).
- Stack restarted via `.termux/boot/start_server.sh`; watchdog chain resumed normally.
- Final topology (exact, shell/grep processes not counted):
  - `s8_server` = 1
  - `watchdog.sh` = 1
  - `tunnel_watchdog.sh` = 1
  - `control_server.py` = 1
  - `cloudflared` = 1
  - port 8001 = LISTENING

## 5. Android (Xiaomi) Verification

- `SharedPreferences` updated: `flutter.server_base_url` = current tunnel URL, `auth_token` =
  new credential (written by file push + `run-as` copy; value never on any command line).
- Cold start with new credential confirmed in `server.log`:
  `/health 200 → POST /set-relay 200 → /languages 200 → /jobs 200 → /events 200 → /jobs polling 200`.
- Negative test: with `auth_token` removed, protected calls (`/jobs`, `/set-relay`) returned
  `401` continuously while public endpoints (`/health`, `/languages`, `/events`) stayed `200`;
  app process remained alive at a normal poll cadence — **no crash, no infinite retry loop**.
- Restore test: `auth_token` restored, next cold start returned to all-`200` operation.

## 6. Authentication Tests

| Test | Result |
|------|--------|
| Old header `X-Auth-Token` (device-local) | 401 PASS |
| Old header (public tunnel) | 401 PASS |
| New header `/jobs` (device-local + public) | 200 PASS |
| New header `/doc-jobs` | 200 PASS |
| New header `POST /set-relay` (protected mutation) | 200 PASS |
| `POST /set-relay` without auth | 401 PASS |
| `GET /jobs?token=<old>` | 401 PASS (query blocked) |
| `GET /jobs?token=<new>` | 401 PASS (query blocked) |
| `X-Auth-Token` remains the only accepted mechanism | PASS |
| control_server `/login` correct → 302 session cookie | 302 PASS |

## 7. APK Secret Check

- Rebuilt `flutter build apk --debug` (Gradle assembleDebug OK).
- `strings` scan (counts only, values not shown):
  - new credential occurrences = **0**
  - old credential occurrences = **0**
  - legacy literal pattern occurrences = **0**

## 8. Log Hygiene

Counts of the new credential value per log (token compared in-device, never displayed):

| Log | New-credential matches |
|-----|------------------------|
| server.log | 0 |
| control.log | 0 |
| watchdog.log | 0 |
| tunnel.log | 0 |
| boot.log | 0 |

server.log indicator scan: `X-Auth` = 0, `?token=` = 0, `auth=` = 0, legacy-token-shape = 0.
No authentication secrets are logged.

## 9. Control Server Check

`POST /login` with the correct new credential returns `302` and sets a 43-character session
cookie with `HttpOnly`. Cookie value verified distinct from the raw credential:

```
cookie_is_session = YES     (cookie ≠ token)
```

## 10. Git Status

- `git status --short` (as of this step): several pre-existing modifications and untracked
  report files; **nothing was committed or pushed** in this or the Phase 2 work.
- Tracked source scan: **no** file under version control contains any token-like literal
  (`[0-9]{8,}mhmd` pattern: 0 matches; no tracked file path contains `token`).
- Historical status: the legacy credential existed in Git history → considered compromised →
  now rotated out and rejected.

## 11. .gitignore Status

- Working-tree `.gitignore` (already modified from Phase 2 work) **includes `token.txt`** under
  the `# --- Logs / secrets ---` section.
- `check-ignore` confirms `token.txt` would be ignored at the repo root.
- Caution for the record: the committed (HEAD) `.gitignore` does **not** yet list `token.txt`;
  the rule exists only in the uncommitted working tree. It takes effect once committed (which is
  intentionally deferred — no commits are allowed in this step).
- The live secret never resides in the repo path anyway (device `HOME` + `/tmp/step6`), so this
  is a hygiene/canonicalization note, not an exposure.

## 12. Remaining Risks

- Historical exposure is irreversible: the legacy credential is in Git history. It has been
  revoked and a fresh one is in force; the historical commit is intentionally left untouched
  (no destructive history rewrite per instructions).
- The legacy value still exists in older artifacts wherever it was copied before this rotation
  (e.g., any pre-rotation backup log/screenshot/documentation). Rotating again later is the
  permanent remedy if any such copy is ever discovered.
- Global (not per-IP) brute-force throttling remains — inherent to the Quick Tunnel (all remote
  clients appear as 127.0.0.1). Mitigated by constant-time compare + 24-char entropy + 429
  backoff.
- control_server (8002) remains HTTP-only on the LAN (unchanged, out of scope).
- `.gitignore` `token.txt` rule is not yet in HEAD.

## 13. Untested Items (unchanged — NOT falsely marked as tested)

- External independent cross-network access (cellular / non-home WAN) to a tunnel URL.
- True physical power-cycle of the S8 (an actual off/on reboot, not just executing the boot
  entrypoint).
- End-to-end UI taps on the Xiaomi (input injection is still blocked by `INJECT_EVENTS`
  SecurityException; the device state was verified via logs, SharedPreferences files, and
  uiautomator dumps).
- Long-duration soak / idle tunnel tenure.

## 14. Final Recommendation

- Keep the new credential in `HOME/token.txt` (perms 600) — rotation is now file-drop plus a
  stack restart.
- When the next natural commit window opens (not now), commit the `.gitignore` change that lists
  `token.txt`.
- Leave Git history untouched; do not rewrite.
- If any pre-rotation artifact holding the legacy value is ever located, simply perform the same
  rotation procedure again.
- Re-run the regression set above after any future server/token change before declaring release.

---

### Files touched this step (runtime/data only — no source code changes)

- S8: `/data/data/com.termux/files/home/token.txt` (replaced, chmod 600)
- S8 temp: `/data/local/tmp/token.new` (used for transfer, then removed), `/data/local/tmp/tok.old` (test fixture, then removed)
- Xiaomi: `shared_prefs/FlutterSharedPreferences.xml` (`server_base_url`, `auth_token`) via `/data/local/tmp/sp.xml` (removed)
- Host working files (secure, chmod 600): `/tmp/step6/token_new.txt`, `/tmp/step6/token_old.txt`
- Repo: this report (`STEP6_PHASE2_1_TOKEN_ROTATION_REPORT.md`), `STEP6_PHASE2_REPORT.md` (previous step)

No commits. No pushes. No history rewrites. No token output anywhere in this report.