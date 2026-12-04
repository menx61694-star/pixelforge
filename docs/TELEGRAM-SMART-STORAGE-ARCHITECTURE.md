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
- Keep Telegram credentials and session material server-side only.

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
- [ ] Verify live production database constraints, RLS, and current row counts.
- [ ] Confirm the Python worker hosting target, persistent secret storage, and outbound connectivity.
- [ ] Review Telegram account safety and recovery requirements.
- [ ] Define and approve upload size / retention / backup policy.
- Gate: do not apply migration or start Telegram login until all pending checks pass.

### Phase 1 — Service foundation
- Python project, dependency pinning, container build, health endpoints, internal authentication, structured logging, secret hygiene, unit tests.
- No Telegram login until secure secret storage and persistent session handling are proven.

### Phase 2 — Telegram connection
- Configure API ID/hash in server secrets.
- Complete interactive account authorization outside chat.
- Verify session persistence and access only to configured private channels.
- Test reconnect/revocation and ensure personal chats are not enumerated.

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

## 10. Information required from the user (only when reached)

Do not request secrets in chat. When Phase 2 begins, ask the user to:
1. Create Telegram API credentials at `my.telegram.org` and enter API ID/API Hash directly into the deployment secret manager.
2. Confirm which private storage channel(s) to use or create.
3. Complete Telegram OTP / two-step verification in the secure server authorization flow.
4. Confirm a hosting account / service if one has not already been selected.

The user has selected Telethon and their existing Telegram account. Hosting and channel setup can use the safest practical default until deployment credentials or a cost decision are genuinely required.
