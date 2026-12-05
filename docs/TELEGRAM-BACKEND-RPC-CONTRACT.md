# PixelForge Telegram Backend RPC Contract

Status: implementation contract draft; not deployed
Branch: `feat/telegram-smart-storage`
Scope: Telegram-only backend boundary for the Android Telethon worker.

## 1. Security boundary

- Browser/admin requests authenticate with the existing Firebase ID-token verification pattern and then require an active `pixel_forge_users` row plus a Telegram-specific permission.
- Android worker requests authenticate only with a random per-device bearer token. The server hashes the presented token with SHA-256 and compares it to `pixel_forge_telegram_worker_devices.token_hash`; Firebase tokens are not worker credentials.
- Only Edge Functions hold the Supabase service-role key. Never place it in Android, browser code, GitHub artifacts, or logs.
- Only the Android app holds Telegram API ID/hash and Telethon StringSession, protected by Android Keystore. These values must never enter Supabase tables, RPC arguments, Edge Function logs, or staging metadata.
- All RPCs below are private implementation details and executable only by `service_role`. Revoke execution from `PUBLIC`, `anon`, and `authenticated`. Use `SECURITY DEFINER`, an empty `search_path`, schema-qualified object names, strict input validation, and explicit row locks.
- No client may provide an owner UID, arbitrary channel/chat ID, staging object path, or document provider reference as an authority. The server derives owner/device from the validated credential and uses server configuration for the Telegram channel allowlist.

## 2. Permission model

Introduce Telegram-only permission keys; do not alias or mutate `drive.*` or `vault.*`:
- `telegram.read`: view Telegram device/job metadata.
- `telegram.write`: create upload/download jobs and pair devices.
- `telegram.delete`: revoke devices and cancel/delete Telegram objects.
- `telegram.manage`: manage pairing, device lifecycle and configuration; admin-only.

Default matrix must be explicit in a separate additive permission migration:
- admin: all four true.
- editor: read/write true; delete/manage false.
- viewer: read true; write/delete/manage false.

The migration must upsert only these new permission keys. It must not rewrite existing permission rows.

## 3. Edge Function surface

Create a separate `telegram-worker` Edge Function. Do not add Telegram branches to `google-drive-files` or `user-management`.

### Admin/Firebase-authenticated operations
- `POST /pairing-challenge`: require `telegram.manage`; generate at least 32 random bytes; return the one-time challenge and expiry; persist only SHA-256 hash; expiry 5 minutes.
- `GET /devices`: require `telegram.read`; return safe device metadata only (never token hash).
- `POST /devices/{id}/revoke`: require `telegram.manage`; mark revoked and revoke active leases for that device. Do not revoke another owner's device.
- `POST /jobs`: require `telegram.write`; create idempotent upload/download job. The server creates a random staging key; ignore/reject caller-supplied paths, Telegram references and owner UID.
- `POST /jobs/{id}/cancel`: require `telegram.delete`; owner-scoped state transition only.

### Android/worker-token-authenticated operations
- `POST /pair`: accept a one-time pairing challenge, atomically consume it, create device row and return the raw random worker token exactly once. Persist only token hash. Challenge cannot be replayed.
- `POST /heartbeat`: update device last-seen/app version; must not renew any job lease.
- `POST /claim`: atomically claim at most one eligible job using `FOR UPDATE SKIP LOCKED`; return job payload plus a new random lease secret exactly once. Enforce max attempts and at most two active jobs per device/account.
- `POST /jobs/{id}/start`: transition leased to running only for matching device, unexpired lease and constant-time hash verification.
- `POST /jobs/{id}/progress`: update monotonic progress and renew the lease only for matching device + current lease secret; throttle to no more than one update per 30 seconds unless terminal.
- `POST /jobs/{id}/complete`: accept only a current lease; validate operation-specific required metadata; server independently verifies staged-object size/hash before success. Do not trust client-reported hash as sole proof. Clear lease fields atomically.
- `POST /jobs/{id}/fail`: accept only a current lease; sanitize error fields; apply bounded retry schedule (1/5/15/30/60 minutes + bounded jitter), max five attempts, and clear lease fields atomically.
- `POST /jobs/{id}/lease-renew`: if kept separate from progress, enforce same lease secret/device checks and a maximum bounded lease extension.

Worker token auth must reject missing, malformed, expired/revoked, unknown, or wrong-scope tokens with generic errors. Rate-limit invalid token attempts. Never log Authorization headers, raw token, lease secret, signed URLs or request bodies containing secrets.

## 4. Database RPC inventory

All function signatures and return types are to be fixed in the SQL migration and covered by pgTAP:
1. `private.telegram_create_pairing_challenge(owner_uid, challenge_hash, expires_at)`
2. `private.telegram_consume_pairing_challenge(challenge_hash, device_label, token_hash, app_version)`
3. `private.telegram_authenticate_worker(token_hash)`
4. `private.telegram_device_heartbeat(device_id, app_version)`
5. `private.telegram_claim_job(device_id, lease_token_hash, lease_expires_at)`
6. `private.telegram_job_start(job_id, device_id, lease_token_hash)`
7. `private.telegram_job_progress(job_id, device_id, lease_token_hash, progress_bytes, lease_expires_at)`
8. `private.telegram_job_complete(job_id, device_id, lease_token_hash, actual_size, actual_sha256, telegram_message_reference)`
9. `private.telegram_job_fail(job_id, device_id, lease_token_hash, error_code, sanitized_error, next_attempt_at)`
10. `private.telegram_revoke_device(owner_uid, device_id)`
11. `private.telegram_cancel_job(owner_uid, job_id)`

The implemented draft signatures are in `supabase/telegram-worker-rpcs.sql`. An additional `private.telegram_create_job(owner_uid, operation, idempotency_key, staging_object_path, document_id, expected_size, expected_sha256)` RPC was added so the trusted Edge Function can create jobs without direct table writes. No function accepts a raw worker token or Telegram credential; the Edge Function hashes worker tokens before calling the DB. All functions are private-schema and service_role-only.

## 5. Required invariants

- Pairing challenge is single-use, short-lived, owner-bound, and stored hashed.
- Worker token is high entropy, returned once, stored hashed, scoped, revocable, and device-bound.
- Heartbeat is independent of job lease.
- Job claim is a single transaction with row lock; no SELECT-then-UPDATE race.
- One current lease secret per job; only matching device + secret can mutate a leased/running job.
- Expired/revoked device leases cannot complete jobs.
- A stale worker cannot overwrite a newer lease/result.
- Idempotency uniqueness is enforced by the database on owner/provider/operation/key.
- Job attempt count never exceeds five; active transfers never exceed two per device/account.
- File size is capped at 2 GiB; progress is non-negative and cannot move backwards.
- Success requires the Edge Function to independently inspect the exact staged object and pass verified size/SHA-256 to the completion RPC; the RPC compares these against expected metadata and commits atomically. Terminal completion is immutable.
- Telegram channel ID and message references are server-controlled and never exposed in public listing responses.
- Browser roles have no direct table access. Service role is the only table/RPC principal.
- RPCs must not be reachable through the exposed PostgREST public schema; use the non-exposed `private` schema and explicit grants.

## 6. Staging contract (not implemented in this step)

- Use a private bucket dedicated to Telegram staging; do not reuse `private-documents` or `public-documents`.
- Object names are generated server-side with cryptographically random identifiers; never use user filenames as object keys.
- Signed capabilities are object-specific, operation-specific, short-lived, and size-limited where the Storage API supports it.
- Browser can upload only the exact object created for its job; worker can download only the exact job object; worker can upload only the exact result object.
- Cleanup is server-controlled; preserve active/retry-eligible jobs; staging retention baseline is 24 hours.
- No signed URL is written to logs, DB rows, analytics, or job responses after its expiry.

## 7. Deployment gates

No production migration, bucket creation, permission-row change, or Edge Function deployment in this contract step.

Before rollout:
- [ ] Implement additive SQL migration and RPCs.
- [ ] Add pgTAP tests for every function grant, owner boundary, replay, race, stale lease, revoked token, idempotency, attempt limit, concurrency limit, monotonic progress and completion integrity.
- [ ] Execute tests on a disposable local Supabase stack; do not use production as the test DB.
- [ ] Implement separate Edge Function and unit tests for Firebase auth, permission checks, worker-token hashing, rate limits, input validation, CORS and secret redaction.
- [ ] Security scan and independent review; zero unresolved Critical/High findings.
- [ ] Google Drive/Supabase provider regression tests pass unchanged.
- [ ] Explicit production migration and deployment approval obtained.

## 8. Known prerequisites

The current foundation table draft does not yet include a separate idempotency request table, staging bucket, published-document Telegram reference columns, or Telegram permissions. The RPC draft uses the foundation's unique idempotency constraint for request deduplication; staging, document references and permissions remain separate additive migrations. The RPC migration is not yet executed on a local test database. This contract does not authorize changing the existing published-document source constraints.
\n## 9. Current RPC draft implementation notes\n\n- The draft adds 12 private RPCs, including the missing idempotent `telegram_create_job` operation.\n- Claim serializes by owner with a transaction-scoped advisory lock, uses `FOR UPDATE SKIP LOCKED`, and enforces the account-wide two-active-job limit.\n- Pairing challenges expire within five minutes and are consumed with a single conditional update. Lease duration is capped at ten minutes; progress is monotonic and throttled to 30 seconds; retries use the approved 1/5/15/30/60-minute schedule plus up to 15 seconds jitter.\n- The completion RPC trusts only the server-side Edge Function as caller. The Edge Function must independently inspect the exact staging object before it supplies verified size/hash; the RPC checks expected metadata and performs the terminal transition.\n- The accompanying pgTAP file currently covers function existence and role grants only. Behavioral, race, and local execution tests remain mandatory.\n