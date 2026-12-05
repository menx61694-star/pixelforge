-- PixelForge Telegram worker foundation.
-- DRAFT ONLY: review against the live production schema and run the security
-- test suite before applying. This file is additive and does not modify Drive.
--
-- Stores only hashes of pairing/worker/lease tokens. Never store Telegram
-- API hashes, OTPs, 2FA passwords, StringSession values, or raw worker tokens.

begin;

create table if not exists public.pixel_forge_telegram_worker_devices (
  id uuid primary key default gen_random_uuid(),
  owner_uid text not null,
  label text not null check (length(btrim(label)) between 1 and 80),
  token_hash text not null unique
    check (token_hash ~ '^[0-9a-f]{64}$'),
  scopes text[] not null default array['heartbeat','jobs:claim','jobs:update','staging:transfer']::text[],
  status text not null default 'active'
    check (status in ('active','revoked')),
  app_version text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz,
  revoked_at timestamptz,
  constraint pixel_forge_telegram_device_revocation_consistent
    check ((status = 'revoked' and revoked_at is not null)
        or (status = 'active' and revoked_at is null))
);

create index if not exists pixel_forge_telegram_devices_owner_status_idx
  on public.pixel_forge_telegram_worker_devices (owner_uid, status, created_at desc);

create table if not exists public.pixel_forge_telegram_pairing_challenges (
  id uuid primary key default gen_random_uuid(),
  owner_uid text not null,
  challenge_hash text not null unique
    check (challenge_hash ~ '^[0-9a-f]{64}$'),
  expires_at timestamptz not null,
  consumed_at timestamptz,
  created_at timestamptz not null default now(),
  constraint pixel_forge_telegram_pairing_expiry_check
    check (expires_at > created_at)
);

create index if not exists pixel_forge_telegram_pairing_owner_expiry_idx
  on public.pixel_forge_telegram_pairing_challenges (owner_uid, expires_at)
  where consumed_at is null;

create table if not exists public.pixel_forge_telegram_storage_jobs (
  id uuid primary key default gen_random_uuid(),
  owner_uid text not null,
  provider text not null default 'telegram' check (provider = 'telegram'),
  operation text not null check (operation in ('upload','download')),
  document_id uuid,
  device_id uuid references public.pixel_forge_telegram_worker_devices(id) on delete set null,
  idempotency_key text not null
    check (length(btrim(idempotency_key)) between 16 and 128),
  status text not null default 'queued'
    check (status in ('queued','leased','running','succeeded','retry_wait','failed','cancelled')),
  attempt_count integer not null default 0 check (attempt_count between 0 and 5),
  max_attempts integer not null default 5 check (max_attempts between 1 and 5),
  next_attempt_at timestamptz,
  lease_token_hash text
    check (lease_token_hash is null or lease_token_hash ~ '^[0-9a-f]{64}$'),
  lease_expires_at timestamptz,
  heartbeat_at timestamptz,
  progress_bytes bigint not null default 0 check (progress_bytes >= 0),
  expected_size bigint check (expected_size is null or expected_size between 0 and 2147483648),
  actual_size bigint check (actual_size is null or actual_size between 0 and 2147483648),
  expected_sha256 text check (expected_sha256 is null or expected_sha256 ~ '^[0-9a-f]{64}$'),
  actual_sha256 text check (actual_sha256 is null or actual_sha256 ~ '^[0-9a-f]{64}$'),
  staging_object_path text,
  telegram_message_reference text,
  error_code text,
  sanitized_error text check (sanitized_error is null or length(sanitized_error) <= 500),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz,
  constraint pixel_forge_telegram_job_attempt_limit
    check (attempt_count <= max_attempts),
  constraint pixel_forge_telegram_job_lease_consistency
    check ((status in ('leased','running') and device_id is not null
            and lease_token_hash is not null and lease_expires_at is not null)
        or (status not in ('leased','running')
            and lease_token_hash is null and lease_expires_at is null)),
  constraint pixel_forge_telegram_job_completion_consistency
    check ((status = 'succeeded' and completed_at is not null
            and actual_size is not null and actual_sha256 is not null)
        or status <> 'succeeded')
);

create unique index if not exists pixel_forge_telegram_jobs_idempotency_unique
  on public.pixel_forge_telegram_storage_jobs
    (owner_uid, provider, operation, idempotency_key);

create index if not exists pixel_forge_telegram_jobs_claim_idx
  on public.pixel_forge_telegram_storage_jobs
    (status, next_attempt_at, created_at)
  where status in ('queued','retry_wait');

create index if not exists pixel_forge_telegram_jobs_device_lease_idx
  on public.pixel_forge_telegram_storage_jobs
    (device_id, lease_expires_at)
  where status in ('leased','running');

-- Browser roles must not read credentials, pairing challenges, lease internals,
-- or job records directly. All access is through reviewed server-side gateways.
alter table public.pixel_forge_telegram_worker_devices enable row level security;
alter table public.pixel_forge_telegram_pairing_challenges enable row level security;
alter table public.pixel_forge_telegram_storage_jobs enable row level security;

revoke all on table public.pixel_forge_telegram_worker_devices from anon, authenticated, public;
revoke all on table public.pixel_forge_telegram_pairing_challenges from anon, authenticated, public;
revoke all on table public.pixel_forge_telegram_storage_jobs from anon, authenticated, public;

grant all on table public.pixel_forge_telegram_worker_devices to service_role;
grant all on table public.pixel_forge_telegram_pairing_challenges to service_role;
grant all on table public.pixel_forge_telegram_storage_jobs to service_role;

comment on table public.pixel_forge_telegram_worker_devices is
  'Telegram worker device registry; token_hash only, never a raw worker token.';
comment on table public.pixel_forge_telegram_pairing_challenges is
  'Single-use Telegram worker pairing challenges; challenge_hash only.';
comment on table public.pixel_forge_telegram_storage_jobs is
  'Telegram-only job queue metadata; lease_token_hash only, no Telegram session secrets.';

commit;
