# PixelForge Telegram Android Worker — Secure Queue Protocol (Proposal)

Status: design proposal only; not implemented
Branch: `feat/telegram-smart-storage`

## 1. Scope and invariants

This protocol connects the Android companion worker to PixelForge without a paid always-on host. The phone makes outbound HTTPS requests to Supabase. The phone is the only runtime that holds the Telegram API credentials and Telethon session.

Invariants:
- Never ship the Supabase service-role key in the APK, browser, or repository.
- Never send Telegram API hash, OTP, 2FA password, or StringSession to Supabase, the browser, logs, or ChatGPT.
- Store the worker device credential and Telegram session only in Android Keystore-backed encrypted app-private storage.
- A worker can claim only Telegram jobs assigned to its owner/account and configured channel allowlist.
- Job state changes must be server-authoritative and lease-protected.
- Existing Supabase and Google Drive paths, permissions, UI, and data remain unchanged.
- No production table, RPC, bucket, or policy is created by this proposal.

## 2. Device enrollment

1. An already-authenticated PixelForge admin opens the separate Telegram Storage page and requests device pairing.
2. The Edge Function verifies the Firebase ID token, active PixelForge user, and a dedicated Telegram worker-management permission.
3. The server creates a cryptographically random, single-use pairing challenge with a short expiry (proposed: 5 minutes). Only a hash of the challenge is stored.
4. The admin scans a QR code or enters the short-lived pairing code in the Android app. The challenge is not written to logs or analytics.
5. The Android app exchanges the challenge over HTTPS. The server atomically consumes it and issues a device-specific high-entropy worker token.
6. The server stores only a cryptographic hash of the worker token, its owner, device ID, scopes, creation/last-seen timestamps, and revocation state.
7. The Android app stores the raw token encrypted using Android Keystore AES-GCM. It is never shown again.
8. Admin can revoke one device without changing the Telegram session or other devices.

Pairing tokens and worker tokens are separate from Firebase user tokens and Telegram credentials. Worker tokens are revocable and scoped to queue/heartbeat/transfer operations only.

## 3. Worker authentication

- Every worker request uses TLS and an Authorization bearer token issued during pairing.
- The Edge Function hashes the presented token and looks up an active, non-revoked device record using server-side privileges.
- The server checks device ownership, allowed operations, and account/channel assignment on every request.
- The APK never connects using the Supabase service-role key and receives no database-wide credentials.
- Rate-limit invalid token attempts and return generic authentication errors.
- Token rotation: pair a replacement token, confirm it is active, then revoke the old token. Revocation must take effect on the next request.
- Heartbeat and job claims include a stable device ID and app version; do not use a hardware identifier or collect unnecessary device fingerprinting.

## 4. Queue and lease state machine

Proposed states:
- `queued`: waiting for an eligible online worker.
- `leased`: atomically claimed by one worker until `lease_expires_at`.
- `running`: worker has acknowledged start and is reporting progress.
- `succeeded`: verified byte count and SHA-256 match the expected result.
- `retry_wait`: transient failure; eligible after `next_attempt_at`.
- `failed`: permanent failure or retry budget exhausted.
- `cancelled`: cancellation accepted before irreversible completion.

Transitions:
- `queued/retry_wait -> leased`: one atomic server-side claim operation.
- `leased -> running`: worker acknowledges using the lease secret.
- `leased/running -> succeeded`: only with valid lease, expected size/hash checks, and final result.
- `leased/running -> retry_wait`: transient error or expired lease; increment attempt count according to policy.
- `queued/leased/running/retry_wait -> cancelled`: authorized admin cancellation; worker checks cancellation between chunks and before final commit.
- A lease expires if heartbeat stops. Expired jobs return to retry eligibility; they must never remain falsely marked as running.

Atomic claim must use a database transaction/row lock (for example `FOR UPDATE SKIP LOCKED`) inside a narrowly scoped RPC. Do not implement claim as separate client-side SELECT then UPDATE operations.

Each claim returns a random lease secret once. Store only its hash in the database. Every acknowledge, heartbeat, progress, completion, or failure mutation must prove the current lease secret and matching device/job IDs. A stale worker cannot complete or overwrite a job after a new worker has claimed it.

Approved initial production baseline (user-approved; freeze unless verification demonstrates a concrete need to change):
- Maximum file size: 2 GiB per file.
- Maximum simultaneous Telegram transfers: 2 per enrolled device/account.
- Local temporary-storage ceiling: 4 GiB; refuse a new transfer if it would exceed the quota or violate the low-disk reserve.
- Low-disk reserve: keep at least 1 GiB free on the device; pause/refuse work rather than filling user storage.
- Staging object retention: 24 hours; cleanup is server-controlled and must preserve active/retry-eligible jobs.
- Maximum attempts: 5 total attempts per job, with retry delays of 1, 5, 15, 30, and 60 minutes plus bounded jitter.
- Job lease: 10 minutes; renew only for the active matching job when a valid lease secret is presented.
- Server Ready device heartbeat: every 60 seconds; device is shown unavailable after 5 minutes without a valid heartbeat.
- Active-job progress update: every 30 seconds when progress changes; progress does not replace lease-secret validation.
- At most 2 transfers may run concurrently; enforce the limit server-side and again in the Android worker.
- Failed job metadata retention: 7 days; completed job metadata retention: 30 days.
- Transfer buffer: 1 MiB application-level streaming buffer; do not buffer entire files in memory.
- Network timeouts: 30 seconds to establish a connection and 120 seconds maximum idle time between transfer progress events. Long transfers remain bounded by renewable job leases, not a single fixed wall-clock timeout.
- If disk space, quota, or expected size limits are exceeded, stop safely, preserve the job's retry/error state, and never mark it successful.
- Telegram/MTProto service limits and the connected account's actual upload/download limits remain authoritative; the 2 GiB application cap is not a claim that Telegram guarantees every file of that size.

## 5. Upload data path

1. Admin selects a file in the dedicated Telegram Storage page.
2. Edge Function authenticates the admin and checks Telegram-specific upload permission.
3. Browser uploads the file to a private, temporary Supabase staging object using a short-lived signed upload capability; it cannot choose an arbitrary storage path.
4. Edge Function creates an idempotent Telegram upload job referencing the staging object and expected byte size/hash.
5. Android worker claims the job, receives a short-lived signed download URL for that exact staging object, and streams it to a bounded local temporary file.
6. Worker verifies expected size/hash, uploads the file to the configured private Telegram storage channel, then reports Telegram message reference, actual size, and SHA-256 using the current lease.
7. Server validates the result and marks the job/document successful. Staging object is deleted only after success and retention rules permit.
8. On failure, staging data remains only for the approved retry window; cleanup is server-controlled.

## 6. Download data path

1. Browser requests a published Telegram document through the PixelForge Edge gateway using document UUID.
2. Gateway confirms published state and Telegram provider reference; it does not expose private channel/message IDs to the browser.
3. Gateway creates a download job for the online worker, or returns a clear unavailable/pending response while the device is offline.
4. Worker claims the job, downloads the exact Telegram message to bounded app-private temporary storage, and verifies size/hash.
5. Worker uploads the result to a private Supabase staging object using a short-lived, object-scoped signed upload capability.
6. Gateway streams the staging object to the browser after verifying the job/document authorization. Staging data is removed under an explicit cleanup policy.
7. The separate “Open in Telegram” mode may expose a Telegram message link only where channel membership and privacy behavior are understood; it is not a public-download fallback.

Range requests must not be advertised until chunked Telegram download, staging, and gateway streaming have been tested end-to-end.

## 7. Suggested server-side records (not migration SQL)

### Worker devices
- `id` UUID, `owner_uid`, `label`, `token_hash`, `scopes`, `status`, `app_version`
- `created_at`, `last_seen_at`, `revoked_at`
- No raw token, Telegram session, API hash, OTP, or 2FA password.

### Storage jobs
- `id` UUID, `provider`, `operation`, `document_id`, `owner_uid`, `device_id`
- `status`, `attempt_count`, `max_attempts`, `next_attempt_at`
- `lease_token_hash`, `lease_expires_at`, `heartbeat_at`, `progress_bytes`
- `expected_size`, `actual_size`, `expected_sha256`, `actual_sha256`
- `staging_object_path`, `telegram_message_reference`
- `error_code`, sanitized `error_message`, timestamps
- No secrets or raw Telegram session material.

### Pairing challenges
- `id`, `owner_uid`, `challenge_hash`, `expires_at`, `consumed_at`, `created_at`
- Challenge value is returned once and never stored in plaintext.

RLS should deny browser access to worker credentials, pairing challenges, and job lease internals. All mutations should pass through authenticated Edge Functions and narrowly scoped server-side RPCs.

## 8. Offline behavior and Android supervisor

- Server Off: no polling; jobs remain queued.
- Server Ready: visible foreground service maintains a lightweight authenticated heartbeat/queue poll.
- Worker Busy: up to 2 bounded Telethon transfers may run concurrently, subject to the approved per-device/account limit and safe session handling; each reports progress.
- Restricted/offline: heartbeat expires; admin shows device unavailable; jobs remain queued or become retry-eligible after lease expiry.
- Force-stop, phone power-off, network loss, or OEM process termination cannot be remotely bypassed. Do not promise instant wake-up or 24×7 availability.
- Poll interval, foreground-service type/permissions, Android 12+ background restrictions, notification permission, Doze, reboot recovery, and OEM battery behavior require device testing before production.

## 9. Required tests before implementation can be approved

- Pairing challenge is single-use, expires, and cannot be replayed.
- Worker token is stored hashed server-side, encrypted on-device, revocable, scoped, and never logged.
- Invalid/revoked token cannot heartbeat, claim, fetch signed URLs, or mutate jobs.
- Two devices racing for one job result in exactly one lease.
- Stale/expired lease cannot complete or overwrite a job.
- Device disappearance causes lease expiry and safe retry without duplicate published documents.
- Upload/download size and SHA-256 mismatch never marks a job successful.
- Signed staging capability is object-scoped, short-lived, and unusable for arbitrary paths.
- Cancellation, retry backoff, maximum attempts, and cleanup behavior are tested.
- Existing Google Drive and Supabase provider regression tests pass unchanged.

## 10. Decisions still required

Before writing migration SQL or implementing the worker API:
- [x] First supervisor test device recorded: itel S23, Android 12/API 31, 4 GB RAM, 50 GB free storage.
- [x] User confirmed the private PixelForge storage channel is owned by the same Telegram account authenticated in the Android worker.
- First-release scope remains both admin upload and website direct download, plus the separately selected Open in Telegram mode; end-to-end implementation tests remain release gates.
- [x] User selected the Android phone as the on-demand worker; Server Ready remains a user-controlled mode, with no silent always-on guarantee.

The protocol and resource-limit baseline have been approved. Do not reopen those decisions without concrete test evidence or a security/platform requirement.

## 11. Current verification status

- [x] User-provided Android screenshot: Telegram authorization and authenticated MTProto connection passed on the itel S23 (Android 12/API 31).
- [x] User-provided Android screenshot: 32 KiB Saved Messages upload/download, SHA-256 integrity, and temporary test-message cleanup passed on the itel S23.
- [x] Chaquopy/Telethon dependency spike passed on the first device: Telethon import/client construction, HTTPS/TLS certificate verification, and app-private file I/O.
- [x] Private PixelForge storage channel ownership confirmed for the same Telegram account authenticated in the Android worker.
- [ ] Production foreground supervisor, pairing/token lifecycle, atomic queue claim, lease/heartbeat RPCs, and staging capabilities remain unimplemented and untested.
- [ ] Screen-off, reboot, force-stop/network-loss recovery, OEM battery behavior, capability reporting, and representative Android 12+ cross-device matrix remain untested.
- [x] Internal technical review completed.
- [x] User approved the refined protocol.
- [x] User approved and froze the initial resource-limit baseline in Section 4.
- [ ] Pairing, worker token, atomic claim, lease, heartbeat, and staging RPCs implemented and tested.
- [ ] Android foreground supervisor implemented and tested.
- [ ] Cross-device Android 12+ matrix and screen-off/reboot/OEM behavior tested.
- [ ] Production database migration reviewed, approved, and applied.
- [ ] PixelForge Admin/Library integration and Google Drive regression suite passed.


## 12. Internal technical review — required refinements before approval

Review outcome: **conditionally sound design; not approved for implementation yet**. The following details must be made explicit in the implementation contract:

1. **Separate device heartbeat from job lease renewal.** A Server Ready heartbeat proves device presence only. It must not extend a job lease unless that worker currently owns the matching job and presents its current lease secret. Job progress/lease renewal must be bounded and must not permit an idle worker to hold a job indefinitely.
2. **Define idempotency at the database boundary.** Upload job creation needs a caller-generated idempotency key and a unique constraint scoped to the owner/provider/operation. Completion must use a stable Telegram destination/message reference and prevent duplicate published-document rows after retries or lease expiry.
3. **Make integrity checks authoritative.** The worker-reported byte count and SHA-256 are claims, not independent proof. The server must verify staged-object size/hash itself before publication; Telegram upload/download verification must compare the actual local stream against the server-approved expected values. Never mark success solely from client-supplied metadata.
4. **Harden staging capabilities.** Signed upload/download capabilities must be restricted to one random object path, one operation, a short expiry, and a maximum byte size where supported. Do not accept client-selected storage paths. Define cleanup for abandoned uploads, expired jobs, and partial objects.
5. **Protect Android secrets from backup and migration.** Exclude Telegram session material, worker token ciphertext, and Keystore-dependent data from Android Auto Backup/device transfer. A replacement phone must be enrolled as a new device; do not copy a Keystore-bound session blob to another phone. Revoke the old device independently.
6. **Specify Android foreground-service lifecycle by API level.** Server Ready must be started by an explicit user action while the app is visible; do not promise silent start after reboot or remote wake-up. Android 12+ restricts background foreground-service starts. Android 14+ requires the matching foreground-service type permission. For target API 35+, a `dataSync` foreground service has a six-hour total limit per 24-hour period and must handle `onTimeout`; the supervisor design must account for this rather than running a permanent dataSync service.
7. **Bound resource use.** Before implementation, define max file size, concurrent transfers (approved baseline: at most 2 per enrolled device/account), temporary disk quota, chunk size, network timeout, retry/backoff limits, staging retention, and behavior when free disk space is low.
8. **Keep provider boundaries explicit.** Telegram-specific tables/RPCs/permissions and Admin UI must remain separate. Existing Google Drive and Supabase paths must not be altered; regression tests remain a release gate.

Official platform constraints checked during this review:
- Supabase secret/service-role keys bypass RLS and must remain server-side only.
- Android 12+ restricts foreground-service starts from background.
- Android 14+ requires declared foreground-service types and matching permissions.
- Android 15+ applies a six-hour/24-hour limit to target-35 `dataSync` foreground services.

## 13. Approval gates still open

Protocol design and resource-limit baseline are user-approved; private-channel ownership and first-device runtime/authentication/small-transfer tests are confirmed. The following implementation and release gates remain open:
- The Android foreground supervisor and queue/lease behavior must be implemented and tested.
- Pairing, worker-token lifecycle, atomic claim, lease, heartbeat, and staging RPCs must be implemented and tested.
- Upload and website direct-download flows must pass end-to-end integrity, authorization, retry, and failure-recovery tests.
- Google Drive and Supabase provider regression tests must pass unchanged before release.

The supported minimum remains Android 12/API 31. Broad Android 12+ compatibility is not verified merely by the minimum target; representative device/OEM testing remains mandatory.


## 14. Mandatory security assurance and release gate

Security is a blocking engineering requirement, not a best-effort checklist. The design cannot promise that a system is impossible to breach; it must minimize attack surface, fail closed, test negative paths, and receive independent review. No production rollout is allowed with unresolved Critical or High severity findings.

### Android client security verification

- [ ] Android Keystore key is non-exportable and AES-GCM is used with a fresh randomized IV for every encryption.
- [ ] Ciphertext is authenticated and bound to its logical key name; swapping encrypted values between fields must fail authentication.
- [ ] Missing, invalidated, corrupted, or undecryptable keys/data fail closed. The app must not silently generate a replacement key while old ciphertext remains.
- [ ] Existing encrypted session format is migrated safely; migration failure must not silently discard a valid session.
- [ ] Telegram session, API Hash, worker token, OTP, and 2FA password are excluded from Android backup/device transfer and all logs.
- [ ] OTP/2FA inputs are cleared after use; secret UI fields disable autofill and sensitive screen capture where supported.
- [ ] Temporary files remain app-private, use generated names, enforce canonical-path containment, bounded size/streaming, and cleanup on every terminal path.
- [ ] Cleartext traffic is disabled; HTTPS uses normal platform certificate validation with no trust-all code or certificate bypass.
- [ ] Manifest permissions and exported components are minimized and reviewed for every supported Android API level.
- [ ] APK and dependency scans are reviewed; signing secrets are restricted to CI secrets and never appear in artifacts/logs.

### Server and protocol negative tests (required before production DB/RPC rollout)

- [ ] Missing, malformed, expired, revoked, replayed, or wrong-device worker tokens cannot heartbeat, claim, read staging objects, or mutate jobs.
- [ ] Owner/account/channel scope is checked server-side on every operation; the Android client cannot choose arbitrary Telegram chats or storage paths.
- [ ] A stale lease, wrong lease secret, wrong device ID, or replayed idempotency key cannot overwrite another worker's result.
- [ ] Unpublished/private files cannot be downloaded without an authorized gateway request.
- [ ] Staging capabilities are short-lived, single-object, operation-scoped, size-bounded where supported, and rejected after expiry/reuse.
- [ ] Path traversal, arbitrary local file access, oversized files, excessive concurrency, low-disk exhaustion, and retry storms fail safely.
- [ ] Server independently verifies byte size and SHA-256 before a job/document is marked successful.
- [ ] Logs, telemetry, crash reports, and error messages contain no OTP, API Hash, StringSession, worker token, signed URL, or sensitive file content.
- [ ] Google Drive and existing Supabase upload/publish/list/download/delete paths pass unchanged regression tests.

### Release decision

Phase 1 security sign-off requires a completed Android vault/lifecycle audit, manifest and TLS review, dependency/APK scan, secret-leak scan, negative authorization tests, Google Drive regression pass, and independent review. Any unresolved Critical/High finding blocks production. Findings accepted as residual risk must be documented with rationale, owner, compensating controls, and explicit approval; a known exploit path must not be waived merely to ship.

The current spike is not production-ready: the production device-token service, queue authorization, private staging capabilities, and server-side negative tests do not yet exist. Passing the Android spike build or the first-device MTProto transfer test does not satisfy this release gate.
