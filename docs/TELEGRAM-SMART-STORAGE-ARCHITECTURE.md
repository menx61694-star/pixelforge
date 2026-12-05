# PixelForge Smart Storage — Telegram (Telethon) Architecture

Status: Phase 0 audit / architecture baseline  
Branch: `feat/telegram-smart-storage`  
Selected integration: Telethon (MTProto), using the user's existing Telegram account.

## 1. Goals and non-goals

### Goals
- Add Telegram as a third storage provider without replacing Supabase Storage or Google Drive.
- Keep one published-document index in Supabase.
- Support admin upload, publish/unpublish, metadata listing, integrity checks, retryable jobs, and deletion lifecycle.
- Support two delivery modes: (a) direct website download through a controlled backend stream, and (b) an explicit Telegram-open action where the viewer has access to the private storage channel.
- Keep Telegram API credentials and Telethon session only on the enrolled Android device in Keystore-backed app-private storage; never expose them to the browser, Supabase, hosted services, logs, or repository.

### Non-goals
- Do not describe Telegram as guaranteed unlimited object storage or a CDN.
- Do not expose private channel IDs, message IDs, session strings, API hashes, or storage credentials to browser code.
- Do not migrate or rewrite existing Supabase / Google Drive documents.
- Do not make Telegram channel contents publicly accessible.

## 2. Repository audit baseline (main)

Inspected source files:
- `supabase/dual-storage-publishing.sql`
- `supabase/functions/google-drive-files/index.ts`
- `supabase/functions/user-management/index.ts`
- `supabase/config.toml`
- `.github/workflows/deploy-phase-2-functions.yml`
- `tests/role-permissions.test.js`
- `admin.js`
- `library.js`

Findings:
1. `pixel_forge_published_documents.source` currently allows only `google_drive` and `supabase`.
2. Its reference constraint currently models Drive rows with `drive_file_id` and Supabase rows with `storage_path`; Telegram needs a separate nullable reference shape and a new source branch.
3. Google Drive public listing returns metadata only; public download verifies a published row before proxying media. Telegram must follow the same publish-before-download contract.
4. The Drive Edge Function verifies Firebase identity and checks `pixel_forge_users` plus `pixel_forge_role_permissions`. Telegram admin actions must use the same active-user and permission model.
5. The browser Library currently normalizes Supabase and Drive documents into a shared document-card model. Telegram should add a provider branch without breaking that normalized model, search, favorites, recents, tags, or preview behavior.
6. Existing Edge Functions run on Deno/TypeScript. Telethon is Python and must run in a separate service; it cannot be imported into a Supabase Edge Function.
7. Existing Edge deployment workflow does not deploy a Python worker.
8. Repository search found no existing Telethon implementation or root Python dependency manifest.
9. The existing public library must not receive Telegram session credentials or raw Telegram file references.
10. `admin.html` already has a dedicated Google Drive navigation entry and a separate `#google-drive` page; Telegram will receive its own navigation entry and page rather than being nested into or substituted for Drive.
11. The role model has distinct `drive.read`, `drive.write`, and `drive.delete` permissions, while the private vault uses `vault.*`. Telegram permissions must be designed separately or explicitly scoped; do not silently reuse Drive permissions or alter Drive role behavior.
12. `admin.js` contains a large shared admin controller with dedicated Google Drive DOM references and handlers. Telegram UI and handlers must be isolated in new, provider-scoped code to avoid touching Drive behavior.
13. The repository references `https://pixelforge-z2in.onrender.com` as an allowed origin, but this alone does not prove that Render is the selected host for the new Python worker. No Render service configuration or persistent-disk/secret-store proof was found in the inspected repository.

> **Architecture supersession notice (2026-12-04):** The server-hosted Python/FastAPI worker model described in Sections 3–10 below is an earlier alternative and is **not the selected deployment architecture**. The selected direction is the user-approved Android on-demand worker described in Section 11 and the authoritative queue/security contract in `TELEGRAM-ANDROID-WORKER-PROTOCOL.md`. Do not implement a hosted Python worker, deploy Telegram credentials to a hosted service, or treat the old endpoint list as current requirements. Sections 3–10 remain historical design context only; reconcile any useful requirements with the Android protocol before implementation.

## 3. Target architecture

Browser (Admin / Library)
  -> Supabase Edge Function gateway
     - validate Firebase ID token
     - verify active PixelForge user and role permission
     - issue short-lived, scoped service request
  -> Python Storage API (FastAPI)
     - validate signed internal request
     - accept bounded upload/download operations
     - persist job state and metadata through Supabase
  -> asynchronous Telethon worker (asyncio)
     - use one server-side Telegram user session
     - read/write only configured private storage channel(s)
     - retry transient Telegram/network failures
     - verify size and SHA-256 after transfer

Supabase remains the system of record for published metadata and job state.
Telegram stores the original binary objects.
Existing Supabase Storage and Google Drive paths remain unchanged.

## 4. Service boundaries

### Supabase Edge gateway
- Public listing: expose only published document metadata.
- Public download: resolve document UUID, confirm published status and provider, then request a streamed file from the private Python service.
- Admin operations: require Firebase authentication and permission checks:
  - upload / retry: `vault.write` (Telegram-specific permission can be introduced only if the role model is extended consistently)
  - publish / unpublish: `vault.publish`
  - delete: a dedicated storage delete permission, or existing `vault.delete` policy if audit confirms it is appropriate.
- Never forward service-role keys or Telegram credentials to the browser.

### Python Storage API
Initial endpoints (internal gateway-to-service only):
- `POST /v1/uploads` — create upload job and accept a file stream.
- `GET /v1/jobs/{job_id}` — inspect job state.
- `POST /v1/jobs/{job_id}/retry` — retry eligible failed jobs.
- `GET /v1/files/{document_id}/content` — stream content after gateway authorization.
- `GET /health/live` and `GET /health/ready` — process and Telegram-session readiness.

### Telethon worker
- Single-writer queue per Telegram account/session to avoid concurrent session corruption.
- Channel allowlist from server configuration; no arbitrary chat ID supplied by the client.
- Upload to configured private channel and persist chat/message identifiers.
- For downloads, resolve the message again using stored chat ID + message ID so expired media references can be refreshed.
- Use bounded concurrency, retry with exponential backoff and jitter, and distinguish permanent from transient failures.
- Verify expected byte size and SHA-256 before marking a transfer successful.

## 5. Proposed additive database model

Do not apply this schema until the existing production schema and constraints have been checked against Supabase.

### Published document extension
Add nullable fields to `pixel_forge_published_documents`:
- `telegram_chat_id` (text; channel identifier)
- `telegram_message_id` (bigint)
- `telegram_file_id` (text; optional Telethon media/document identifier)
- `sha256` (text)
- `storage_status` (text; e.g. active, missing, failed)
- `original_filename` (text)

Extend source constraint to allow `telegram`, and extend the reference constraint so:
- Drive: drive_file_id present; storage_path and Telegram reference fields absent.
- Supabase: storage_path present; Drive and Telegram reference fields absent.
- Telegram: Telegram chat/message reference present; Drive and storage_path absent.

Keep existing rows valid and preserve their IDs, owners, tags, timestamps, and published flags. Use a new migration with explicit constraint names discovered from the live schema; do not assume generated constraint names.

### Job table
Create `pixel_forge_storage_jobs` with:
- UUID primary key
- provider, operation, document_id
- status, attempt_count, max_attempts
- expected_size, actual_size, sha256
- error_code, sanitized_error
- created_by, created_at, updated_at, completed_at

Enable RLS, revoke browser access, and grant service-role access only unless a later review justifies a narrow policy. Never store OTPs, API hashes, session strings, or access credentials in job rows.

## 6. Security controls

- Existing Telegram account session is equivalent to account access. Store it only in the hosting platform's secret store or encrypted persistent secret volume.
- Never commit `*.session`, `StringSession` values, `.env`, API hashes, OTPs, or two-step verification passwords.
- Add secret-file patterns to `.gitignore` before any login flow is implemented.
- Require TLS between gateway and Python service.
- Authenticate gateway-to-service requests using a rotatable high-entropy service secret or signed short-lived requests; do not trust CORS as authentication.
- Apply upload size limits, MIME/extension validation, filename sanitization, rate limits, and per-user authorization.
- Do not let users select arbitrary Telegram channels or chats.
- Public downloads must verify the published document row on every request.
- Log operation IDs and outcomes, not credentials or raw Telegram session data.
- Provide a documented session revocation/reconnect procedure.

## 7. Download behavior

### Direct website download
1. Browser requests the PixelForge document endpoint by document UUID.
2. Gateway confirms the row exists, is published, and has `source = telegram`.
3. Gateway authenticates its request to the Python service.
4. Python service resolves the stored channel/message and streams bytes.
5. Support HTTP Range only if the Telethon download implementation and proxy layer can safely honor it; otherwise return a correct non-range response. Do not advertise byte-range support until tested.
6. Never redirect to a private Telegram message for this mode.

### Open in Telegram
Only expose this option when a valid Telegram message link can be generated and the user is expected to have channel access. This mode may require channel membership and must not be treated as a public-download fallback.

## 8. Reliability and operational safeguards

- Idempotency key for upload jobs.
- SHA-256 and exact byte-count verification.
- Queue backpressure and maximum concurrent transfers.
- Retry only transient errors; do not retry revoked sessions or invalid channels indefinitely.
- Health check includes Telegram authorization and configured-channel access without exposing secrets.
- Periodic reconciliation checks that indexed channel messages still exist.
- Backup metadata separately; Telegram channel storage is not a substitute for a tested recovery plan.
- Monitor account restrictions, Telegram rate limits, API terms, and hosting egress/transfer costs.

## 9. Implementation phases and gates

### Phase 0 — Audit and architecture
- [x] Inspect current source schema and provider constraints in repository.
- [x] Inspect Drive gateway authentication and authorization pattern.
- [x] Inspect Library provider normalization and Admin upload entry points.
- [x] Confirm Telethon requires a separate Python service.
- [x] Inspect Admin navigation/page structure and confirm Telegram needs a separate page/tab from Google Drive.
- [x] Inspect role-permission model and identify Drive-specific permissions that must remain untouched.
- [x] Search repository for Python/Render worker deployment configuration; no worker configuration or persistent storage proof found. An existing Render origin is only a clue, not confirmation of the worker host.
- [x] Verify live production database constraints, RLS, and current row counts (read-only audit; 56 existing published rows remain Google Drive; no Telegram rows or migration).
- [x] Replace the hosted-Python assumption with the selected Android on-demand worker; no paid hosting or hosted Telegram secrets. Chaquopy runtime and outbound HTTPS/TLS were tested on the first device.
- [x] Review Telegram account safety and recovery requirements; private PixelForge channel ownership confirmed, Android Keystore-backed secret storage and device re-enrollment/revocation rules documented.
- [x] Define and approve upload size, concurrency, temporary storage, staging retention, retry, and metadata retention limits (Section 16).
- Gate: Phase 0 audit/design checks are reconciled. The first-device runtime/authentication/small-transfer spike is evidence only; it does not authorize production schema changes or release. Production database objects remain gated until their additive migration, RLS, RPC, and rollback design is reviewed in the relevant implementation phase.

### Phase 1 — Android service foundation
- Build the native Kotlin companion app around the verified isolated Chaquopy/Telethon spike.
- Implement explicit Server Off / Ready controls, foreground-service lifecycle, notification/permissions, capability report, network state, and lightweight supervisor.
- Implement secure Android Keystore storage, backup exclusions, device enrollment scaffolding, structured redacted logs, and bounded worker invocation.
- Add unit/contract tests for lifecycle state transitions and fail-closed behavior. Do not add production queue credentials or service-role keys to the APK.

**Mandatory Phase 1 security gate (must pass before Phase 2 is marked complete):**
- [ ] Android Keystore AES-GCM vault audit: non-exportable key, authenticated encryption, key/value binding, corruption/key-invalidation behavior, atomic persistence, and legacy-session migration.
- [ ] Secret lifecycle audit: OTP/2FA/API Hash/session are not logged, backed up, exposed in UI snapshots, or retained longer than required; clear one-time credentials after use.
- [ ] Device-specific worker-token design and lifecycle review: scoped, hashed server-side, encrypted on-device, revocable, rotation-safe, and never transferable by backup.
- [ ] Android manifest/foreground-service permission audit for each supported API level; no unnecessary exported components or permissions.
- [ ] Private file handling audit: app-private paths, canonical path validation, bounded streaming/temp storage, cleanup on failure, and no arbitrary path access.
- [ ] Network audit: HTTPS only, platform certificate validation, cleartext disabled, no permissive trust manager or certificate bypass.
- [ ] Dependency and APK security scan; review dependency provenance and build/signing configuration.
- [ ] Negative authorization tests: missing/invalid/revoked token, wrong device, wrong owner, wrong job/lease, replay, and unauthorized file access must fail closed.
- [ ] Secret-leak scan of repository, APK contents, CI logs, runtime logs, crash messages, and artifacts.
- [ ] Google Drive and Supabase regression tests pass unchanged.
- [ ] Independent security review; no unresolved Critical/High findings before production approval.

Threat scenarios to explicitly test: stolen/reused worker token, private-file access without publication/authorization, replayed job mutations, session extraction from backup/local storage, privilege escalation, path traversal, expired/reused staging capability, stale-worker overwrite, sensitive log leakage, oversized-file/concurrency DoS, and low-disk exhaustion.

### Phase 2 — Telegram connection hardening
- The first-device Telegram authorization and MTProto connectivity smoke test is already verified; do not repeat it as an uncompleted prerequisite.
- Harden the in-app credential/session vault and document reconnect, revoke, clear-session, and replacement-device enrollment flows.
- Verify access only to the configured private PixelForge channel; do not enumerate personal chats/dialogs.
- Test session persistence across app restart and app update, plus explicit disconnect/revocation. Keep production credentials local to the device and never request secrets in chat.

### Phase 3 — Metadata and job persistence
- Add reviewed additive migration and verification SQL.
- Add upload job state machine, idempotency, retry rules, and audit trail.

### Phase 4 — Upload and integrity
- Upload test files to private channel.
- Verify message mapping, exact size, SHA-256, retry, duplicate detection, and crash recovery.

### Phase 5 — Direct website download
- Add authorized gateway route and private streaming service.
- Test published/unpublished behavior, access control, large files, interrupted downloads, and range behavior.

### Phase 6 — Admin and Public Library integration
- Add a dedicated **Telegram Storage** tab in the Admin page; Telegram settings, connection status, uploads, jobs, retries, and Telegram-specific actions live only in this tab.
- Keep the existing Google Drive Admin tab and its UI, handlers, API calls, permissions, and data flow unchanged. Do not refactor, rename, move, or reuse Google Drive controls for Telegram.
- Implement Telegram admin UI and handlers as separate, provider-scoped modules/functions; do not modify Google Drive integration files unless a strictly shared interface change is proven necessary and separately reviewed.
- Normalize Telegram metadata into the current Library card model through a new provider branch.
- Preserve search, filters, tags, favorites, recents, and preview behavior.
- Add regression checks confirming the Google Drive tab and existing Drive upload/list/publish/download paths remain unchanged.

### Phase 7 — Telegram-open mode
- Generate a valid Telegram link only for accessible storage channel messages.
- Explain membership requirements in UI and test with a non-member account.

### Phase 8 — Regression, security, and release
- Run existing repository tests plus new contract/integration tests.
- Verify Supabase and Google Drive upload, publish, unpublish, delete, and download remain unchanged.
- Deploy to staging first; production only after explicit release approval.

## 10. User input and secret-handling policy

The earlier hosted-worker onboarding checklist in this section is superseded by the Android on-demand worker decision in Section 11 and the approved protocol. Do not ask the user to configure a paid hosting account or enter Telegram API credentials into a server secret manager.

When the in-app Telegram connection flow is ready for the user:
- The user creates Telegram API credentials at `my.telegram.org` and enters API ID/API Hash directly into the Android app.
- The user completes OTP and optional 2-step verification only inside the Android app.
- Never request OTP, API Hash, 2FA password, StringSession, worker token, or signing secrets in ChatGPT or repository files.
- A replacement Android device must be enrolled separately; do not transfer Keystore-bound session data.


## 11. Selected deployment direction — Android on-demand worker

User decision:
- Worker machine: user's Android phone.
- Availability target: phone is normally with the user; Telegram processing should start when a PixelForge job is waiting, rather than keeping a heavy Telethon transfer process active while idle.
- Hosting services requiring payment-card verification are not selected.

### Runtime model

Use a lightweight Android-side supervisor and an on-demand transfer worker:

1. A small supervisor checks the authenticated Supabase job queue while the device is available.
2. When a Telegram job is claimed, the supervisor starts the Telethon worker for that job.
3. The worker processes the bounded job, records progress/result, and exits after completion or a controlled failure.
4. The supervisor remains available for the next job; it must not keep a transfer loop or open transfer resources running while idle.
5. Admin status must distinguish `device_offline`, `supervisor_online`, `worker_busy`, `telegram_disconnected`, and `ready`. A queued job must never be shown as running until the phone has actually claimed it.

### Important Android limitation

This is an on-demand *worker* design, not a guarantee that a fully powered-down process can be remotely started. If Android kills the supervisor, force-stops Termux, reboots, suspends its network, or applies OEM battery restrictions, Supabase cannot directly wake a process that is no longer running. Therefore:
- The supervisor needs a supported Android background/foreground execution strategy and a measured polling interval.
- Termux:Boot may be evaluated for reboot recovery, but it is not proof of uninterrupted operation.
- Battery-optimization exemptions and a wake lock may improve availability but do not guarantee it.
- The UI must show last heartbeat and queue delay; do not promise instant start or 24×7 uptime before device-specific soak tests.
- If the user explicitly force-stops the app or the phone is off, jobs remain queued and resume after the supervisor reconnects.

### Network and security boundary

- The Android phone makes outbound authenticated requests to Supabase; no public inbound phone IP, router port-forwarding, or public tunnel is required for queue polling.
- Do not put the Supabase service-role key in the Android app, Termux scripts, browser, or repository.
- Before implementation, define a narrowly scoped worker identity and atomic job-claim/lease/heartbeat RPCs. A job lease must expire safely if the phone disappears mid-job.
- Keep Telegram API credentials and the Telethon session only on the Android device in app-private/protected storage. Never ask the user to paste OTP, API hash, or session material into ChatGPT.
- The Android supervisor must process only configured Telegram storage jobs and allowlisted private channel(s).

### Phase 0 additions and gate

- [x] User selected Android as the worker machine and on-demand job execution as the desired operating model.
- [x] Confirm exact Android phone model and Android version: itel S23, Android 12/API 31.
- [x] Record device capacity: 4 GB RAM and 50 GB free storage. OEM background-process restrictions and battery behavior remain untested.
- [x] Select native Kotlin supervisor + embedded Python/Chaquopy; isolated runtime/dependency spike passed on the itel S23. Production supervisor lifecycle is not implemented.
- [ ] Release validation pending: verify reboot recovery, screen-off network behavior, battery impact, and recovery after force-stop/network loss on representative devices.
- [x] Design and review least-privilege worker authentication, atomic job claiming, leases, heartbeat, and retry semantics in the user-approved protocol. Production RPCs are not implemented.
- [x] Confirm upload-size, temporary-download/staging, retention, and backup limits for the local-device workflow; approved baseline is recorded in Section 16 and the protocol.
- Gate status: the isolated runtime spike passed on the first device and the secure queue protocol/resource limits were reviewed and approved. Telegram authentication and a small real transfer were subsequently tested. Production queue/RPC/database objects and the foreground supervisor remain unimplemented; do not claim production on-demand availability.


## 12. Device compatibility policy — Android 12 and newer

User requirement:
- The Android worker must be designed for a range of phones because the user may switch devices.
- Minimum supported Android version: Android 12 (API 31).
- Target compatibility: Android 12 and every later Android release supported by the chosen runtime; do not bind the design to one handset model.

### Compatibility principles

- Treat Android API level and OEM battery policy as separate compatibility dimensions. Android 12+ alone does not guarantee background execution.
- Keep the Telegram job protocol and Python/Telethon worker device-independent. Device-specific behavior belongs in a small supervisor/runtime adapter.
- On first setup, detect and report Android version/API level, CPU ABI, available storage, battery-optimization state, notification permission state, and whether the supervisor is permitted to run.
- Do not hard-code one phone model, vendor, screen size, or CPU ABI.
- Fail closed with a clear compatibility message when the device cannot safely run the selected Python/Telethon runtime; do not silently lose jobs.

### Android platform constraints to design for

- Android 12 / API 31+: background foreground-service starts are restricted, with limited exemptions. The app must not assume a background job can always start a foreground service.
- Android 13 / API 33+: notification permission behavior must be handled; the user must be able to see the active server/worker state when a foreground notification is required.
- Android 14 / API 34+: foreground services require valid declared service types and matching permissions/prerequisites.
- Android 15 and later: re-check current foreground-service, background-start, and execution-time rules against the exact target SDK before release.
- WorkManager is suitable for deferrable/retryable work, but periodic work has a minimum 15-minute interval and is not an instant job-wakeup mechanism.
- OEM battery managers may impose additional restrictions beyond Android API-level rules. Test screen-off, Doze, app standby, reboot, and vendor-specific battery settings on representative devices.

### Proposed user-facing operating modes

1. **Server Off:** no queue listener; new Telegram jobs remain queued in Supabase. No instant wake-up is promised.
2. **Server Ready:** user starts the supervisor while PixelForge is expected to use Telegram. A visible persistent notification indicates that the phone is available. The lightweight supervisor checks/receives jobs; the Telethon transfer worker starts only after a job is claimed.
3. **Worker Busy:** a claimed upload/download runs with visible progress. On completion, the transfer worker exits and the supervisor returns to Ready.
4. **Disconnected / Restricted:** heartbeat expires or Android prevents execution; Admin shows the phone as unavailable and leaves jobs queued for retry.

This explicit Ready/Off control is the portable baseline. Any push-triggered wake-up optimization is optional and must be tested separately; it cannot be the only mechanism relied on for correctness.

### Cross-device validation matrix

Before claiming support for a phone:
- Android 12 (API 31) baseline device.
- Android 13 (API 33) device, including notification permission handling.
- Android 14 (API 34) device, including foreground-service type/permission validation.
- Newer Android release(s) available at release time.
- At least two OEM battery-management implementations where practical.

For each test device:
- Install/setup from a clean state and verify CPU ABI/runtime availability.
- Start Server Ready from the visible app/terminal and verify notification/heartbeat.
- Lock screen and verify queue pickup and bounded transfer behavior.
- Test Wi-Fi to mobile-data transition and temporary network loss.
- Reboot and verify the documented manual/boot recovery path.
- Test app process kill and explicit force-stop; confirm jobs remain queued and do not become falsely marked as running.
- Measure idle battery/network use and transfer memory/storage headroom.
- Verify switching to a different Android 12+ phone can re-register the worker without migrating or exposing the Telegram session; session migration must be a deliberate secure re-authorization/recovery action.

### Revised Phase 0 device gate

- [x] User set minimum supported Android version to Android 12 (API 31) and requested device-independent support for later versions.
- [x] Select native Kotlin + Chaquopy and validate Telethon import/client construction, app-private storage, and HTTPS/TLS on the itel S23 arm64-v8a device. Cross-device ABI/package availability remains a release validation item.
- [x] Define Server Off / Ready / Busy / Restricted state semantics in the protocol. Actual foreground-service transitions and notification behavior remain unimplemented and must be tested before release.
- [ ] Implement a device capability report; do not assume all Android 12+ OEM builds behave identically.
- [ ] Validate the compatibility matrix on representative devices before declaring broad support.
- [x] Complete review of least-privilege worker authentication, atomic job claim/lease/heartbeat, retry, and local staging/retention design. Implementation and tests remain open.
- Gate: no claim of universal Android 12+ background availability. The dependency spike is verified only on the itel S23; capability reporting, foreground-service behavior, OEM lifecycle testing, and the representative-device matrix remain release gates. Jobs remain queued whenever the device is unavailable.


## 13. Portable Android runtime decision — native supervisor + embedded Python

### Decision

Use a small native Android companion app as the supported runtime:
- Kotlin owns the Android lifecycle, Server Off/Ready controls, foreground notification, capability checks, network state, and supervisor.
- A user-visible foreground service runs the lightweight supervisor while Server Ready is enabled.
- Embed Python with the current open-source Chaquopy Gradle plugin; invoke the Telethon job handler from Kotlin only after an authenticated job is claimed.
- The Telethon transfer handler runs as a bounded task inside the app process, reports progress/results to the supervisor, and releases resources after each job.
- WorkManager may be used for deferrable recovery/maintenance, but not as an instant queue listener or a substitute for a visible Ready service.
- Keep the Python worker logic in a device-independent module so it can be tested separately and potentially reused by another supported runtime later.

### Why this is the baseline instead of Termux

- Termux is useful for development experiments, but its own project README warns that Android 12+ may kill phantom processes and processes using excessive CPU. Therefore it is not a safe default for a user-facing cross-device service.
- A native foreground service gives the app an explicit, user-visible Ready state and lets Android-specific lifecycle/permission handling live in Kotlin rather than relying on a terminal process.
- Chaquopy is documented as open-source/free, supports Android API 24+, and supports current Android ABIs including arm64-v8a and x86_64; older 32-bit ARM support is limited to older Python versions. The build must select only the ABIs actually tested and required.
- This choice avoids requiring Termux installation and separate plugin apps on every phone. It does not eliminate Android/OEM background restrictions.

### Mandatory dependency spike before implementation

The choice is architectural, not yet proven for Telethon. Before adopting it in the app:
1. Build a throwaway minimal Android test app with Kotlin + Chaquopy; do not modify the PixelForge website/Admin or Google Drive code for this spike.
2. Verify the selected Python version and Chaquopy plugin build against the project's actual Android Gradle Plugin/Gradle toolchain.
3. Install Telethon and its required dependencies for Android arm64-v8a; verify imports and login-free client construction. Do not enter account credentials during this test.
4. Verify TLS/network access, file read/write in app-private storage, cancellation, bounded transfer task lifecycle, and clean shutdown.
5. Verify APK size, startup time, memory use, and compatibility on Android 12/API 31 and a newer Android release.
6. Investigate any package requiring native extensions (for example optional acceleration packages); do not make optional native acceleration a hard dependency.
7. If Telethon or a required dependency cannot be built/reliably run with Chaquopy, stop and compare a Python-for-Android service-only build or a Termux-based explicitly user-managed fallback. Do not silently change the chosen runtime.

### Android execution behavior

- Server Ready is started from a visible user action and displays a persistent notification while the supervisor is active.
- The service must use the correct foreground-service type and permissions for the actual transfer behavior and target SDK. Re-check current Android 14+ type prerequisites and Android 15+ data-sync timeout/boot restrictions at implementation time.
- Android 12+ background-start restrictions mean a background push must not be assumed to start the service in every circumstance. If the app is Off or the OS has restricted it, leave jobs queued and notify the user when the app next becomes available.
- No silent always-on claim: the user controls Ready/Off, sees heartbeat and last contact, and can stop the service.
- Termux may remain a developer diagnostic tool only; it is not the production runtime baseline.

### Status

- [x] Selected native Kotlin supervisor + embedded Python/Chaquopy as the proposed portable baseline.
- [x] Prove Telethon 1.46.0 and dependencies install/import on Chaquopy 17.2.0 / Python 3.13 / arm64-v8a on the itel S23.
- [x] Verify the isolated Android spike builds with AGP 8.13.2 / Gradle 8.13. This is a standalone spike, not an Android module integrated into the website repository.
- [ ] Release validation pending: verify foreground-service behavior and permissions across Android 12+ versions.
- [ ] Release validation pending: measure APK size, RAM, storage, startup, screen-off behavior, and battery/network use across representative devices.
- Gate: no production Android runtime implementation until the dependency spike passes. If it fails, document the failure and review alternatives before switching runtime.


## 14. Chaquopy + Telethon dependency compatibility pre-check

### Documentation findings (research only; not a build test)

- Current Chaquopy documentation lists version 17.2.0, Python 3.10–3.15, Android Gradle Plugin 7.3–9.5, and minimum Android API 24.
- Current documented ABIs include `arm64-v8a` and `x86_64`; 32-bit `armeabi-v7a` is available only with Python 3.11 and older. A production APK must declare its ABI filters explicitly.
- Chaquopy 17.2.0 supports Python 3.13. Python 3.13 is the initial candidate for the spike, not yet a locked production choice.
- Telethon's current stable installation guide documents `cryptg` as optional. Without it, Telethon uses the pure-Python `pyaes` implementation. `aiohttp` is optional for WebDocument downloads; it is not a baseline requirement for ordinary Telegram file transfers. Avoid `cryptg` in the first spike because it adds native-wheel/ABI complexity.
- These documents establish a plausible dependency path, not proof that the complete Telethon dependency graph builds or runs on Android.

### Repository and execution-environment audit

- The PixelForge repository has no root Android Gradle project or existing Android companion module at the inspected branch.
- The inspected workspace has Java available, but no `gradle`, `adb`, or Android SDK command available. Therefore an APK build, emulator install, or Android runtime test cannot be truthfully reported from this environment.
- Do not insert an unverified Android Gradle project into the website repository just to claim a dependency test. Keep the Android spike isolated from the existing web app and Google Drive implementation.

### Spike configuration to test in a separate Android sample project

- Chaquopy Gradle plugin: 17.2.0.
- Candidate Python: 3.13.
- Initial ABI: `arm64-v8a` (add `x86_64` only for emulator testing; do not include 32-bit ABI with Python 3.13).
- Initial Python requirement: `Telethon` only; do not require `cryptg`, `Pillow`, or `hachoir` for the first import/connectivity smoke test.
- Smoke test: import `telethon`, instantiate `TelegramClient` with dummy non-secret values without connecting or logging in, create/write/delete a small file in app-private storage, and perform a TLS request from the Android runtime.
- Follow-up test: test upload/download with a dedicated test account/channel only after the dependency/build smoke test passes and credentials are provisioned securely outside chat.

### Result and gate

- [x] Official Chaquopy version/Python/AGP/API/ABI matrix reviewed.
- [x] Telethon optional native acceleration path identified; keep `cryptg` out of initial spike.
- [x] PixelForge repo checked for existing Android Gradle module; none found in inspected paths.
- [x] Current workspace checked for build prerequisites; Gradle, Android SDK and adb are unavailable.
- [x] Create/build the isolated Android sample in an Android-capable CI environment.
- [x] Verify Telethon import, client construction, TLS and app-private file I/O on arm64-v8a on the itel S23.
- [x] Verify APK on Android 12/API 31 (itel S23). A newer Android version is not yet device-tested; broad compatibility remains unverified.
- Gate: the initial dependency/runtime spike is verified on one Android 12/API 31 device. This does not verify cross-version compatibility or the production supervisor lifecycle. Telegram authentication and a small test transfer have since passed; production worker implementation and migration remain separately gated.


## 15. Isolated Android spike scaffold

A separate `android-worker-spike/` project has been added on the feature branch. It does not modify the website/Admin/Google Drive code or the production app because no Android app module existed in the repository.

### Contents

- Gradle Kotlin DSL sample project.
- Chaquopy 17.2.0, Python 3.13, Android Gradle Plugin 8.13.2, Kotlin 2.2.20.
- Initial ABI filters: `arm64-v8a` and `x86_64` (emulator); no 32-bit ABI with Python 3.13.
- Telethon 1.46.0 package requirement.
- Minimal Kotlin Activity starts Python and displays the smoke-test result.
- Python smoke test imports Telethon, constructs a TelegramClient with an empty StringSession and dummy API values (no login/network), and verifies app-private file write/read/delete.
- GitHub Actions workflow builds the debug APK and uploads it as a 7-day artifact.

### Explicit limitations

- CI APK assembly does not execute Python code on an Android device/emulator.
- The smoke test deliberately does not connect to Telegram, authenticate, transfer files, or test TLS/network.
- Foreground service, notification, screen-off, OEM battery behavior, and device-switch tests remain out of scope.
- No secrets or Telegram credentials are included.

### CI status — latest verified build

- [x] Isolated spike scaffold committed and key files re-fetched from the feature branch.
- [x] CI configured to install Python 3.13 and build a local pure-Python `pyaes==1.6.1` wheel for Chaquopy.
- [x] Latest GitHub Actions run for commit `3230b0ace27d74f87b79d0481e5a8731724f3c0d` completed with conclusion `success` (run #5, run ID `47349473615`).
- [x] Job steps verified: Python 3.13 setup, local pyaes wheel build, Gradle setup, `assembleDebug`, and APK artifact upload all completed successfully.
- [x] Debug APK artifact `pixelforge-telegram-worker-spike-debug` exists (21,862,476 bytes; SHA-256 `893ef6c108d0a3ad8329cab359092567fe418d07b1e1806538f036cd3c832e9c`; expires 2026-12-11).
- [x] Installed APK and received user-provided on-device result: Telethon import, TelegramClient construction, and app-private file I/O PASS; Telethon 1.46.0 / Python 3.13.16.
- [x] HTTPS/TLS probe added in commit `4098ed214f790c56d6040fa0376cbc57b1db37d6`; fresh APK build and artifact upload verified in GitHub Actions run #6 (run ID `47351393349`, commit `4098ed214f790c56d6040fa0376cbc57b1db37d6`). Artifact `pixelforge-telegram-worker-spike-debug`, 21,864,428 bytes, SHA-256 `ad66b242ff7091064053a6f6f05f17c8eea2c4ba1e5697b37cbe5fb3ae02d1f8`, expires 2026-12-11.
- [x] User-provided on-device screenshot confirms HTTPS/TLS certificate verification PASS (HTTP 204), alongside Telethon 1.46.0 import/client construction, Python 3.13.16, and app-private storage I/O PASS.
- [x] Isolated on-device MTProto auth UI and Python flow scaffold committed: local API ID/API Hash entry, phone-code request, OTP verification, optional 2FA, encrypted StringSession persistence, authenticated `get_me()` connectivity check, and disconnect/clear.
- [x] Android Keystore AES-GCM vault added for API credentials and session; OTP and 2FA password are not persisted. No chats/dialogs/messages are enumerated.
- [x] Python auth module syntax check passed in GitHub Actions.
- [x] APK build and artifact upload for the auth scaffold passed in run #10 (run ID `47355219666`). Artifact `pixelforge-telegram-worker-spike-debug`, 21,873,401 bytes, SHA-256 `b7ada4ba4ed4cd1f468de05da804c2461749d64fe078a65092351885560d7072`, expires 2026-12-11.
- [x] Install the auth-flow APK and validate the local credential vault, Telegram authorization/OTP flow, and authenticated MTProto `get_me()` check on the user's own account. No credentials or OTP were shared in chat.
- [x] Test a small real upload/download through the authenticated MTProto connection; 32 KiB Saved Messages transfer, SHA-256 integrity, and temporary test-message cleanup passed. Production channel workflow and large-file tests remain pending.
- [ ] Test foreground service, screen-off execution, and OEM battery behavior in later gated tests.
- Gate: CI APK assembly, the initial dependency/runtime smoke test, on-device Telegram authorization/MTProto connectivity, and a 32 KiB upload/download integrity test are verified on the itel S23. Foreground supervisor lifecycle, cross-device behavior, production queue/RPCs, production channel workflows, and end-to-end PixelForge integration remain pending. No production migration or release is authorized by these spike results.


## 16. Approved resource-limit baseline

The user approved this initial production-oriented baseline for the Telegram worker. Treat these values as frozen; change them only when a concrete device, security, Telegram-platform, or measured performance result requires it.

| Limit | Approved baseline |
|---|---:|
| Maximum file size | 2 GiB |
| Simultaneous transfers | 2 |
| Local temporary-storage ceiling | 4 GiB |
| Minimum free-disk reserve | 1 GiB |
| Staging object retention | 24 hours |
| Maximum attempts per job | 5 total |
| Retry delays | 1, 5, 15, 30, 60 minutes + bounded jitter |
| Job lease | 10 minutes |
| Server Ready heartbeat | 60 seconds |
| Device unavailable threshold | 5 minutes without heartbeat |
| Active-job progress update | 30 seconds when progress changes |
| Failed job metadata retention | 7 days |
| Completed job metadata retention | 30 days |
| Application streaming buffer | 1 MiB |
| Connection establishment timeout | 30 seconds |
| Maximum idle time between transfer progress events | 120 seconds |

Enforcement requirements:
- Apply the file-size, concurrency, job-attempt, lease, and staging rules server-side; repeat applicable checks in the Android worker.
- Never buffer an entire file in memory. Stream through bounded buffers and app-private temporary files.
- Refuse/pause work when the 4 GiB quota or 1 GiB free-space reserve would be violated.
- Device heartbeat is separate from job lease renewal. Only the active worker with the current lease secret can renew that job's lease.
- Staging cleanup must not delete objects belonging to active or retry-eligible jobs.
- The 2 GiB app cap is not a guarantee that Telegram accepts every file up to that size; Telegram's current limits and the connected account's capabilities remain authoritative.
- These are initial defaults, not a promise of 24×7 Android execution. If the phone is unavailable, jobs remain queued/retryable.

## 17. Telegram database foundation validation (2026-12-05)

- [x] Re-fetched and reviewed `supabase/telegram-worker-foundation.sql` and `supabase/tests/telegram-worker-foundation.test.sql` from the feature branch.
- [x] Confirmed the live Supabase project is healthy and the three Telegram foundation tables are not yet present before validation.
- [x] Executed the foundation DDL inside a database transaction, followed by 15 equivalent schema/RLS/privilege assertions. All 15 returned `passed: true`.
- [x] Rolled back the validation transaction. The three Telegram tables were not retained in production; no production migration was applied.
- [ ] The committed pgTAP test file itself has not yet been run through `supabase test db` on a local Supabase stack. The remote transactional assertion run is a separate validation and must not be described as a completed local pgTAP run.
- [ ] Before applying any production migration, run the committed pgTAP file locally and review the full RLS/grant model and server-side RPC/Edge Function authorization design.
- Gate: the transactional schema/RLS/privilege checks passed; local pgTAP execution, RPC/Edge Function implementation, worker pairing, and production migration remain pending. Google Drive tables, functions, and records were not changed by this validation.

## 18. Backend RPC security contract (2026-12-05)

- [x] Re-inspected the current Firebase identity and active-role authorization patterns in `google-drive-files` and `user-management`.
- [x] Confirmed the deployed Edge Function inventory contains no Telegram worker gateway; no Telegram function was deployed or replaced.
- [x] Added `docs/TELEGRAM-BACKEND-RPC-CONTRACT.md` defining separate Firebase-admin and worker-token operation surfaces, Telegram-only permission keys, RPC inventory, lease/claim invariants, staging constraints, and release gates.
- [x] Confirmed this contract explicitly preserves Drive-specific code and permission keys and does not authorize production migration/deployment.
- [ ] SQL RPC migration and pgTAP negative/race tests are not implemented.
- [ ] Telegram Edge Function and its unit/security tests are not implemented.
- [ ] Staging bucket/capability flow, Telegram published-document fields, and additive permission rows are not implemented.
- Gate: security contract documented and committed; implementation and all runtime/database tests remain pending. No production database or deployed Edge Function was changed.


## 19. Telegram backend RPC SQL draft (2026-12-05)

- [x] Added `supabase/telegram-worker-rpcs.sql` with 12 private, `SECURITY DEFINER`, empty-search-path RPCs for pairing challenge create/consume, worker authentication, heartbeat, idempotent job creation, atomic claim, start, progress, completion, failure, device revoke and job cancel.
- [x] Added service_role-only function execution grants and explicit revokes from PUBLIC, anon and authenticated.
- [x] Added `supabase/tests/telegram-worker-rpcs.test.sql` with 48 structural pgTAP assertions covering all 12 function signatures and execution grants.
- [x] Hardened account-wide two-job claim concurrency with an owner-scoped transaction advisory lock; added idempotency-key parameter consistency checks and bounded retry jitter.
- [x] Updated the RPC contract to record the added job-creation RPC and the Edge Function's independent staging-object verification responsibility.
- [ ] SQL migration has not been executed on a disposable local Supabase database; syntax and runtime behavior remain unverified.
- [ ] Structural pgTAP suite has not been executed locally.
- [ ] Behavioral pgTAP tests for replay, owner isolation, race conditions, stale/revoked leases, retry limits, concurrency, progress and completion integrity remain pending.
- [ ] Edge Function, staging bucket, permission migration and published-document Telegram references remain unimplemented.
- Gate: implementation draft and structural test draft committed to the feature branch only. No production database, deployed function, Drive code, or Drive permissions were changed. Do not apply this migration to production.


## 20. Local Supabase validation workflow preparation (2026-12-05)

- [x] Copied the Telegram foundation and RPC SQL into ordered Supabase migrations: `20261205000100_telegram_worker_foundation.sql` and `20261205000200_telegram_worker_rpcs.sql`.
- [x] Kept the original root SQL drafts for review; both migration copies were updated in lockstep after null-input validation hardening.
- [x] Added `.github/workflows/telegram-rpc-local-tests.yml` to start a disposable Supabase stack on GitHub Actions, apply migrations with `supabase db reset --local`, run pgTAP, and stop the stack.
- [x] Expanded RPC structural tests to 50 assertions, including SECURITY DEFINER and empty search_path checks.
- [ ] GitHub Actions workflow has not yet been observed running; migration SQL and pgTAP remain unverified at runtime.
- [ ] Behavioral tests (pairing replay, owner isolation, simultaneous claim race, lease expiry/revocation, retry ceiling, idempotency collision and transfer integrity) remain pending.
- Gate: only repository files/workflow changed on `feat/telegram-smart-storage`; no production DB or deployed Edge Function was used. Google Drive remains untouched.
