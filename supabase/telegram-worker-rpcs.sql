-- PixelForge Telegram worker RPC layer.
-- DRAFT ONLY: additive, feature-branch implementation. Do not apply to production
-- until local Supabase + pgTAP + Edge Function tests and explicit approval pass.
-- All RPCs are private-schema/service_role-only. No Telegram secrets are stored.

begin;

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to service_role;

-- Admin gateway: create a short-lived, owner-bound challenge. The caller must
-- already have verified Firebase identity + telegram.manage in the Edge Function.
create or replace function private.telegram_create_pairing_challenge(
  p_owner_uid text, p_challenge_hash text, p_expires_at timestamptz
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid;
begin
  if nullif(btrim(p_owner_uid), '') is null
     or p_challenge_hash is null or p_expires_at is null
     or p_challenge_hash !~ '^[0-9a-f]{64}$'
     or p_expires_at <= clock_timestamp()
     or p_expires_at > clock_timestamp() + interval '5 minutes' then
    raise exception 'invalid pairing challenge' using errcode = '22023';
  end if;
  insert into public.pixel_forge_telegram_pairing_challenges
    (owner_uid, challenge_hash, expires_at)
  values (p_owner_uid, p_challenge_hash, p_expires_at)
  returning id into v_id;
  return v_id;
end;
$$;

-- Worker gateway: consume once and bind the new device to the challenge owner.
create or replace function private.telegram_consume_pairing_challenge(
  p_challenge_hash text, p_device_label text, p_token_hash text, p_app_version text
) returns table(device_id uuid, owner_uid text, scopes text[])
language plpgsql security definer set search_path = ''
as $$
declare v_owner text; v_device uuid; v_scopes text[];
begin
  if p_challenge_hash is null or p_token_hash is null or p_device_label is null
     or p_challenge_hash !~ '^[0-9a-f]{64}
     or length(btrim(coalesce(p_device_label,''))) not between 1 and 80 then
    raise exception 'invalid pairing request' using errcode = '22023';
  end if;

  update public.pixel_forge_telegram_pairing_challenges c
     set consumed_at = clock_timestamp()
   where c.challenge_hash = p_challenge_hash
     and c.consumed_at is null
     and c.expires_at > clock_timestamp()
  returning c.owner_uid into v_owner;
  if v_owner is null then
    raise exception 'pairing challenge invalid or already used' using errcode = '28000';
  end if;

  insert into public.pixel_forge_telegram_worker_devices
    (owner_uid, label, token_hash, app_version, last_seen_at)
  values (v_owner, btrim(p_device_label), p_token_hash,
          nullif(left(coalesce(p_app_version,''),40),''), clock_timestamp())
  returning id, scopes into v_device, v_scopes;
  return query select v_device, v_owner, v_scopes;
end;
$$;

-- Worker authentication lookup. Edge Function must hash the presented bearer
-- token and must never log it or return token_hash to the client.
create or replace function private.telegram_authenticate_worker(p_token_hash text)
returns table(device_id uuid, owner_uid text, scopes text[], app_version text)
language sql security definer set search_path = ''
as $$
  select d.id, d.owner_uid, d.scopes, d.app_version
  from public.pixel_forge_telegram_worker_devices d
  where p_token_hash ~ '^[0-9a-f]{64}$'
    and d.token_hash = p_token_hash and d.status = 'active'
    and d.revoked_at is null
  limit 1;
$$;

create or replace function private.telegram_device_heartbeat(
  p_device_id uuid, p_app_version text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices
     set last_seen_at = clock_timestamp(),
         app_version = coalesce(nullif(left(coalesce(p_app_version,''),40),''), app_version)
   where id = p_device_id and status = 'active' and revoked_at is null;
  return found;
end;
$$;

-- Admin gateway: idempotent job creation. p_staging_object_path must be generated
-- by the trusted Edge Function, never accepted from browser input.
create or replace function private.telegram_create_job(
  p_owner_uid text, p_operation text, p_idempotency_key text,
  p_staging_object_path text, p_document_id uuid default null,
  p_expected_size bigint default null, p_expected_sha256 text default null
) returns table(job_id uuid, job_status text, was_created boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_status text; v_created boolean := false;
begin
  if nullif(btrim(p_owner_uid),'') is null
     or p_operation is null or p_idempotency_key is null or p_staging_object_path is null
     or p_operation not in ('upload','download')
     or length(btrim(coalesce(p_idempotency_key,''))) not between 16 and 128
     or nullif(btrim(coalesce(p_staging_object_path,'')),'') is null
     or (p_expected_size is not null and p_expected_size not between 0 and 2147483648)
     or (p_expected_sha256 is not null and p_expected_sha256 !~ '^[0-9a-f]{64}$') then
    raise exception 'invalid Telegram job request' using errcode = '22023';
  end if;

  insert into public.pixel_forge_telegram_storage_jobs
    (owner_uid, operation, idempotency_key, staging_object_path,
     document_id, expected_size, expected_sha256)
  values
    (p_owner_uid, p_operation, p_idempotency_key, p_staging_object_path,
     p_document_id, p_expected_size, p_expected_sha256)
  on conflict (owner_uid, provider, operation, idempotency_key) do nothing
  returning id, status into v_id, v_status;

  if v_id is not null then
    v_created := true;
  else
    select j.id, j.status into v_id, v_status
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = p_owner_uid and j.provider = 'telegram'
      and j.operation = p_operation and j.idempotency_key = p_idempotency_key;
    if exists (
      select 1 from public.pixel_forge_telegram_storage_jobs j
      where j.id = v_id and (
        j.staging_object_path is distinct from p_staging_object_path
        or j.document_id is distinct from p_document_id
        or j.expected_size is distinct from p_expected_size
        or j.expected_sha256 is distinct from p_expected_sha256
      )
    ) then
      raise exception 'idempotency key reused with different job parameters' using errcode = '22023';
    end if;
  end if;
  return query select v_id, v_status, v_created;
end;
$$;

-- Claim uses one UPDATE ... FROM a FOR UPDATE SKIP LOCKED candidate. Expired
-- leases are made retryable first; heartbeat alone never extends a lease.
create or replace function private.telegram_claim_job(
  p_device_id uuid, p_lease_token_hash text, p_lease_expires_at timestamptz
) returns table(
  job_id uuid, owner_uid text, operation text, document_id uuid,
  staging_object_path text, expected_size bigint, expected_sha256 text,
  attempt_count integer, lease_expires_at timestamptz
)
language plpgsql security definer set search_path = ''
as $$
declare v_owner text; v_count integer;
begin
  if p_lease_token_hash is null or p_lease_expires_at is null
     or p_lease_token_hash !~ '^[0-9a-f]{64}
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid lease request' using errcode = '22023';
  end if;

  select d.owner_uid into v_owner
  from public.pixel_forge_telegram_worker_devices d
  where d.id = p_device_id and d.status = 'active' and d.revoked_at is null
  for update;
  if v_owner is null then raise exception 'worker unavailable' using errcode = '28000'; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         error_code = case when j.attempt_count >= j.max_attempts then 'lease_expired_max_attempts' else j.error_code end,
         updated_at = clock_timestamp()
   where j.owner_uid = v_owner and j.status in ('leased','running')
     and j.lease_expires_at <= clock_timestamp();

  -- Serialize claims across all devices belonging to the same account so two
  -- simultaneous workers cannot both pass the account-wide concurrency check.
  perform pg_advisory_xact_lock(hashtextextended(v_owner, 0));

  select count(*) into v_count
  from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = v_owner and j.status in ('leased','running')
    and j.lease_expires_at > clock_timestamp();
  if v_count >= 2 then return; end if;

  return query
  with candidate as (
    select j.id
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = v_owner and j.status in ('queued','retry_wait')
      and (j.next_attempt_at is null or j.next_attempt_at <= clock_timestamp())
      and j.attempt_count < j.max_attempts
    order by j.created_at
    for update skip locked
    limit 1
  )
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'leased', device_id = p_device_id,
         lease_token_hash = p_lease_token_hash,
         lease_expires_at = p_lease_expires_at,
         attempt_count = j.attempt_count + 1,
         heartbeat_at = null, updated_at = clock_timestamp()
    from candidate c
   where j.id = c.id
  returning j.id, j.owner_uid, j.operation, j.document_id,
            j.staging_object_path, j.expected_size, j.expected_sha256,
            j.attempt_count, j.lease_expires_at;
end;
$$;

create or replace function private.telegram_job_start(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'running', updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'leased' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_progress(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_progress_bytes bigint, p_lease_expires_at timestamptz
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_progress_bytes is null or p_lease_expires_at is null
     or p_progress_bytes < 0
     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid progress update' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set progress_bytes = p_progress_bytes, heartbeat_at = clock_timestamp(),
         lease_expires_at = p_lease_expires_at, updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and p_progress_bytes >= j.progress_bytes
     and (j.heartbeat_at is null or j.heartbeat_at <= clock_timestamp() - interval '30 seconds')
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

-- The Edge Function must independently inspect the exact staged object and pass
-- verified metadata. This RPC checks it against expected metadata atomically.
create or replace function private.telegram_job_complete(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_actual_size bigint, p_actual_sha256 text, p_telegram_message_reference text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_actual_size is null or p_actual_sha256 is null
     or p_actual_size not between 0 and 2147483648
     or p_actual_sha256 !~ '^[0-9a-f]{64}$'
     or length(coalesce(p_telegram_message_reference,'')) > 200 then
    raise exception 'invalid completion metadata' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'succeeded', actual_size = p_actual_size,
         actual_sha256 = p_actual_sha256,
         telegram_message_reference = nullif(p_telegram_message_reference,''),
         completed_at = clock_timestamp(), updated_at = clock_timestamp(),
         lease_token_hash = null, lease_expires_at = null,
         device_id = null, error_code = null, sanitized_error = null
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and (j.expected_size is null or j.expected_size = p_actual_size)
     and (j.expected_sha256 is null or j.expected_sha256 = p_actual_sha256)
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_fail(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_error_code text, p_sanitized_error text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare v_delay integer;
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null
           else clock_timestamp() + (
             case j.attempt_count when 1 then interval '1 minute'
               when 2 then interval '5 minutes' when 3 then interval '15 minutes'
               when 4 then interval '30 minutes' else interval '60 minutes' end
           ) + (random() * interval '15 seconds') end,
         error_code = case when coalesce(p_error_code,'') ~ '^[a-z0-9_]{1,64}$' then p_error_code else 'worker_error' end,
         sanitized_error = left(regexp_replace(coalesce(p_sanitized_error,''), '[[:cntrl:]]', ' ', 'g'), 500),
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_revoke_device(
  p_owner_uid text, p_device_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices d
     set status = 'revoked', revoked_at = clock_timestamp()
   where d.id = p_device_id and d.owner_uid = p_owner_uid and d.status = 'active';
  if not found then return false; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         error_code = 'device_revoked', updated_at = clock_timestamp()
   where j.device_id = p_device_id and j.status in ('leased','running');
  return true;
end;
$$;

create or replace function private.telegram_cancel_job(
  p_owner_uid text, p_job_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'cancelled', device_id = null, lease_token_hash = null,
         lease_expires_at = null, next_attempt_at = null,
         error_code = 'cancelled_by_owner', updated_at = clock_timestamp()
   where j.id = p_job_id and j.owner_uid = p_owner_uid
     and j.status in ('queued','retry_wait','leased','running');
  return found;
end;
$$;

-- Default-deny: only the trusted Edge Function service role may execute RPCs.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as signature
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname like 'telegram\_%' escape '\'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.signature);
    execute format('grant execute on function %s to service_role', r.signature);
  end loop;
end;
$$;

commit;

     or p_token_hash !~ '^[0-9a-f]{64}
     or length(btrim(coalesce(p_device_label,''))) not between 1 and 80 then
    raise exception 'invalid pairing request' using errcode = '22023';
  end if;

  update public.pixel_forge_telegram_pairing_challenges c
     set consumed_at = clock_timestamp()
   where c.challenge_hash = p_challenge_hash
     and c.consumed_at is null
     and c.expires_at > clock_timestamp()
  returning c.owner_uid into v_owner;
  if v_owner is null then
    raise exception 'pairing challenge invalid or already used' using errcode = '28000';
  end if;

  insert into public.pixel_forge_telegram_worker_devices
    (owner_uid, label, token_hash, app_version, last_seen_at)
  values (v_owner, btrim(p_device_label), p_token_hash,
          nullif(left(coalesce(p_app_version,''),40),''), clock_timestamp())
  returning id, scopes into v_device, v_scopes;
  return query select v_device, v_owner, v_scopes;
end;
$$;

-- Worker authentication lookup. Edge Function must hash the presented bearer
-- token and must never log it or return token_hash to the client.
create or replace function private.telegram_authenticate_worker(p_token_hash text)
returns table(device_id uuid, owner_uid text, scopes text[], app_version text)
language sql security definer set search_path = ''
as $$
  select d.id, d.owner_uid, d.scopes, d.app_version
  from public.pixel_forge_telegram_worker_devices d
  where p_token_hash ~ '^[0-9a-f]{64}$'
    and d.token_hash = p_token_hash and d.status = 'active'
    and d.revoked_at is null
  limit 1;
$$;

create or replace function private.telegram_device_heartbeat(
  p_device_id uuid, p_app_version text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices
     set last_seen_at = clock_timestamp(),
         app_version = coalesce(nullif(left(coalesce(p_app_version,''),40),''), app_version)
   where id = p_device_id and status = 'active' and revoked_at is null;
  return found;
end;
$$;

-- Admin gateway: idempotent job creation. p_staging_object_path must be generated
-- by the trusted Edge Function, never accepted from browser input.
create or replace function private.telegram_create_job(
  p_owner_uid text, p_operation text, p_idempotency_key text,
  p_staging_object_path text, p_document_id uuid default null,
  p_expected_size bigint default null, p_expected_sha256 text default null
) returns table(job_id uuid, job_status text, was_created boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_status text; v_created boolean := false;
begin
  if nullif(btrim(p_owner_uid),'') is null
     or p_operation is null or p_idempotency_key is null or p_staging_object_path is null
     or p_operation not in ('upload','download')
     or length(btrim(coalesce(p_idempotency_key,''))) not between 16 and 128
     or nullif(btrim(coalesce(p_staging_object_path,'')),'') is null
     or (p_expected_size is not null and p_expected_size not between 0 and 2147483648)
     or (p_expected_sha256 is not null and p_expected_sha256 !~ '^[0-9a-f]{64}$') then
    raise exception 'invalid Telegram job request' using errcode = '22023';
  end if;

  insert into public.pixel_forge_telegram_storage_jobs
    (owner_uid, operation, idempotency_key, staging_object_path,
     document_id, expected_size, expected_sha256)
  values
    (p_owner_uid, p_operation, p_idempotency_key, p_staging_object_path,
     p_document_id, p_expected_size, p_expected_sha256)
  on conflict (owner_uid, provider, operation, idempotency_key) do nothing
  returning id, status into v_id, v_status;

  if v_id is not null then
    v_created := true;
  else
    select j.id, j.status into v_id, v_status
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = p_owner_uid and j.provider = 'telegram'
      and j.operation = p_operation and j.idempotency_key = p_idempotency_key;
    if exists (
      select 1 from public.pixel_forge_telegram_storage_jobs j
      where j.id = v_id and (
        j.staging_object_path is distinct from p_staging_object_path
        or j.document_id is distinct from p_document_id
        or j.expected_size is distinct from p_expected_size
        or j.expected_sha256 is distinct from p_expected_sha256
      )
    ) then
      raise exception 'idempotency key reused with different job parameters' using errcode = '22023';
    end if;
  end if;
  return query select v_id, v_status, v_created;
end;
$$;

-- Claim uses one UPDATE ... FROM a FOR UPDATE SKIP LOCKED candidate. Expired
-- leases are made retryable first; heartbeat alone never extends a lease.
create or replace function private.telegram_claim_job(
  p_device_id uuid, p_lease_token_hash text, p_lease_expires_at timestamptz
) returns table(
  job_id uuid, owner_uid text, operation text, document_id uuid,
  staging_object_path text, expected_size bigint, expected_sha256 text,
  attempt_count integer, lease_expires_at timestamptz
)
language plpgsql security definer set search_path = ''
as $$
declare v_owner text; v_count integer;
begin
  if p_lease_token_hash is null or p_lease_expires_at is null
     or p_lease_token_hash !~ '^[0-9a-f]{64} clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid lease request' using errcode = '22023';
  end if;

  select d.owner_uid into v_owner
  from public.pixel_forge_telegram_worker_devices d
  where d.id = p_device_id and d.status = 'active' and d.revoked_at is null
  for update;
  if v_owner is null then raise exception 'worker unavailable' using errcode = '28000'; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         error_code = case when j.attempt_count >= j.max_attempts then 'lease_expired_max_attempts' else j.error_code end,
         updated_at = clock_timestamp()
   where j.owner_uid = v_owner and j.status in ('leased','running')
     and j.lease_expires_at <= clock_timestamp();

  -- Serialize claims across all devices belonging to the same account so two
  -- simultaneous workers cannot both pass the account-wide concurrency check.
  perform pg_advisory_xact_lock(hashtextextended(v_owner, 0));

  select count(*) into v_count
  from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = v_owner and j.status in ('leased','running')
    and j.lease_expires_at > clock_timestamp();
  if v_count >= 2 then return; end if;

  return query
  with candidate as (
    select j.id
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = v_owner and j.status in ('queued','retry_wait')
      and (j.next_attempt_at is null or j.next_attempt_at <= clock_timestamp())
      and j.attempt_count < j.max_attempts
    order by j.created_at
    for update skip locked
    limit 1
  )
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'leased', device_id = p_device_id,
         lease_token_hash = p_lease_token_hash,
         lease_expires_at = p_lease_expires_at,
         attempt_count = j.attempt_count + 1,
         heartbeat_at = null, updated_at = clock_timestamp()
    from candidate c
   where j.id = c.id
  returning j.id, j.owner_uid, j.operation, j.document_id,
            j.staging_object_path, j.expected_size, j.expected_sha256,
            j.attempt_count, j.lease_expires_at;
end;
$$;

create or replace function private.telegram_job_start(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'running', updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'leased' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_progress(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_progress_bytes bigint, p_lease_expires_at timestamptz
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_progress_bytes is null or p_lease_expires_at is null
     or p_progress_bytes < 0
     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid progress update' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set progress_bytes = p_progress_bytes, heartbeat_at = clock_timestamp(),
         lease_expires_at = p_lease_expires_at, updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and p_progress_bytes >= j.progress_bytes
     and (j.heartbeat_at is null or j.heartbeat_at <= clock_timestamp() - interval '30 seconds')
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

-- The Edge Function must independently inspect the exact staged object and pass
-- verified metadata. This RPC checks it against expected metadata atomically.
create or replace function private.telegram_job_complete(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_actual_size bigint, p_actual_sha256 text, p_telegram_message_reference text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_actual_size is null or p_actual_sha256 is null
     or p_actual_size not between 0 and 2147483648
     or p_actual_sha256 !~ '^[0-9a-f]{64}$'
     or length(coalesce(p_telegram_message_reference,'')) > 200 then
    raise exception 'invalid completion metadata' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'succeeded', actual_size = p_actual_size,
         actual_sha256 = p_actual_sha256,
         telegram_message_reference = nullif(p_telegram_message_reference,''),
         completed_at = clock_timestamp(), updated_at = clock_timestamp(),
         lease_token_hash = null, lease_expires_at = null,
         device_id = null, error_code = null, sanitized_error = null
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and (j.expected_size is null or j.expected_size = p_actual_size)
     and (j.expected_sha256 is null or j.expected_sha256 = p_actual_sha256)
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_fail(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_error_code text, p_sanitized_error text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare v_delay integer;
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null
           else clock_timestamp() + (
             case j.attempt_count when 1 then interval '1 minute'
               when 2 then interval '5 minutes' when 3 then interval '15 minutes'
               when 4 then interval '30 minutes' else interval '60 minutes' end
           ) + (random() * interval '15 seconds') end,
         error_code = case when coalesce(p_error_code,'') ~ '^[a-z0-9_]{1,64}$' then p_error_code else 'worker_error' end,
         sanitized_error = left(regexp_replace(coalesce(p_sanitized_error,''), '[[:cntrl:]]', ' ', 'g'), 500),
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_revoke_device(
  p_owner_uid text, p_device_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices d
     set status = 'revoked', revoked_at = clock_timestamp()
   where d.id = p_device_id and d.owner_uid = p_owner_uid and d.status = 'active';
  if not found then return false; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         error_code = 'device_revoked', updated_at = clock_timestamp()
   where j.device_id = p_device_id and j.status in ('leased','running');
  return true;
end;
$$;

create or replace function private.telegram_cancel_job(
  p_owner_uid text, p_job_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'cancelled', device_id = null, lease_token_hash = null,
         lease_expires_at = null, next_attempt_at = null,
         error_code = 'cancelled_by_owner', updated_at = clock_timestamp()
   where j.id = p_job_id and j.owner_uid = p_owner_uid
     and j.status in ('queued','retry_wait','leased','running');
  return found;
end;
$$;

-- Default-deny: only the trusted Edge Function service role may execute RPCs.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as signature
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname like 'telegram\_%' escape '\'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.signature);
    execute format('grant execute on function %s to service_role', r.signature);
  end loop;
end;
$$;

commit;

     or length(btrim(coalesce(p_device_label,''))) not between 1 and 80 then
    raise exception 'invalid pairing request' using errcode = '22023';
  end if;

  update public.pixel_forge_telegram_pairing_challenges c
     set consumed_at = clock_timestamp()
   where c.challenge_hash = p_challenge_hash
     and c.consumed_at is null
     and c.expires_at > clock_timestamp()
  returning c.owner_uid into v_owner;
  if v_owner is null then
    raise exception 'pairing challenge invalid or already used' using errcode = '28000';
  end if;

  insert into public.pixel_forge_telegram_worker_devices
    (owner_uid, label, token_hash, app_version, last_seen_at)
  values (v_owner, btrim(p_device_label), p_token_hash,
          nullif(left(coalesce(p_app_version,''),40),''), clock_timestamp())
  returning id, scopes into v_device, v_scopes;
  return query select v_device, v_owner, v_scopes;
end;
$$;

-- Worker authentication lookup. Edge Function must hash the presented bearer
-- token and must never log it or return token_hash to the client.
create or replace function private.telegram_authenticate_worker(p_token_hash text)
returns table(device_id uuid, owner_uid text, scopes text[], app_version text)
language sql security definer set search_path = ''
as $$
  select d.id, d.owner_uid, d.scopes, d.app_version
  from public.pixel_forge_telegram_worker_devices d
  where p_token_hash ~ '^[0-9a-f]{64}$'
    and d.token_hash = p_token_hash and d.status = 'active'
    and d.revoked_at is null
  limit 1;
$$;

create or replace function private.telegram_device_heartbeat(
  p_device_id uuid, p_app_version text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices
     set last_seen_at = clock_timestamp(),
         app_version = coalesce(nullif(left(coalesce(p_app_version,''),40),''), app_version)
   where id = p_device_id and status = 'active' and revoked_at is null;
  return found;
end;
$$;

-- Admin gateway: idempotent job creation. p_staging_object_path must be generated
-- by the trusted Edge Function, never accepted from browser input.
create or replace function private.telegram_create_job(
  p_owner_uid text, p_operation text, p_idempotency_key text,
  p_staging_object_path text, p_document_id uuid default null,
  p_expected_size bigint default null, p_expected_sha256 text default null
) returns table(job_id uuid, job_status text, was_created boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_status text; v_created boolean := false;
begin
  if nullif(btrim(p_owner_uid),'') is null
     or p_operation is null or p_idempotency_key is null or p_staging_object_path is null
     or p_operation not in ('upload','download')
     or length(btrim(coalesce(p_idempotency_key,''))) not between 16 and 128
     or nullif(btrim(coalesce(p_staging_object_path,'')),'') is null
     or (p_expected_size is not null and p_expected_size not between 0 and 2147483648)
     or (p_expected_sha256 is not null and p_expected_sha256 !~ '^[0-9a-f]{64}$') then
    raise exception 'invalid Telegram job request' using errcode = '22023';
  end if;

  insert into public.pixel_forge_telegram_storage_jobs
    (owner_uid, operation, idempotency_key, staging_object_path,
     document_id, expected_size, expected_sha256)
  values
    (p_owner_uid, p_operation, p_idempotency_key, p_staging_object_path,
     p_document_id, p_expected_size, p_expected_sha256)
  on conflict (owner_uid, provider, operation, idempotency_key) do nothing
  returning id, status into v_id, v_status;

  if v_id is not null then
    v_created := true;
  else
    select j.id, j.status into v_id, v_status
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = p_owner_uid and j.provider = 'telegram'
      and j.operation = p_operation and j.idempotency_key = p_idempotency_key;
    if exists (
      select 1 from public.pixel_forge_telegram_storage_jobs j
      where j.id = v_id and (
        j.staging_object_path is distinct from p_staging_object_path
        or j.document_id is distinct from p_document_id
        or j.expected_size is distinct from p_expected_size
        or j.expected_sha256 is distinct from p_expected_sha256
      )
    ) then
      raise exception 'idempotency key reused with different job parameters' using errcode = '22023';
    end if;
  end if;
  return query select v_id, v_status, v_created;
end;
$$;

-- Claim uses one UPDATE ... FROM a FOR UPDATE SKIP LOCKED candidate. Expired
-- leases are made retryable first; heartbeat alone never extends a lease.
create or replace function private.telegram_claim_job(
  p_device_id uuid, p_lease_token_hash text, p_lease_expires_at timestamptz
) returns table(
  job_id uuid, owner_uid text, operation text, document_id uuid,
  staging_object_path text, expected_size bigint, expected_sha256 text,
  attempt_count integer, lease_expires_at timestamptz
)
language plpgsql security definer set search_path = ''
as $$
declare v_owner text; v_count integer;
begin
  if p_lease_token_hash is null or p_lease_expires_at is null
     or p_lease_token_hash !~ '^[0-9a-f]{64} clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid lease request' using errcode = '22023';
  end if;

  select d.owner_uid into v_owner
  from public.pixel_forge_telegram_worker_devices d
  where d.id = p_device_id and d.status = 'active' and d.revoked_at is null
  for update;
  if v_owner is null then raise exception 'worker unavailable' using errcode = '28000'; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         error_code = case when j.attempt_count >= j.max_attempts then 'lease_expired_max_attempts' else j.error_code end,
         updated_at = clock_timestamp()
   where j.owner_uid = v_owner and j.status in ('leased','running')
     and j.lease_expires_at <= clock_timestamp();

  -- Serialize claims across all devices belonging to the same account so two
  -- simultaneous workers cannot both pass the account-wide concurrency check.
  perform pg_advisory_xact_lock(hashtextextended(v_owner, 0));

  select count(*) into v_count
  from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = v_owner and j.status in ('leased','running')
    and j.lease_expires_at > clock_timestamp();
  if v_count >= 2 then return; end if;

  return query
  with candidate as (
    select j.id
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = v_owner and j.status in ('queued','retry_wait')
      and (j.next_attempt_at is null or j.next_attempt_at <= clock_timestamp())
      and j.attempt_count < j.max_attempts
    order by j.created_at
    for update skip locked
    limit 1
  )
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'leased', device_id = p_device_id,
         lease_token_hash = p_lease_token_hash,
         lease_expires_at = p_lease_expires_at,
         attempt_count = j.attempt_count + 1,
         heartbeat_at = null, updated_at = clock_timestamp()
    from candidate c
   where j.id = c.id
  returning j.id, j.owner_uid, j.operation, j.document_id,
            j.staging_object_path, j.expected_size, j.expected_sha256,
            j.attempt_count, j.lease_expires_at;
end;
$$;

create or replace function private.telegram_job_start(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'running', updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'leased' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_progress(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_progress_bytes bigint, p_lease_expires_at timestamptz
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_progress_bytes is null or p_lease_expires_at is null
     or p_progress_bytes < 0
     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid progress update' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set progress_bytes = p_progress_bytes, heartbeat_at = clock_timestamp(),
         lease_expires_at = p_lease_expires_at, updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and p_progress_bytes >= j.progress_bytes
     and (j.heartbeat_at is null or j.heartbeat_at <= clock_timestamp() - interval '30 seconds')
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

-- The Edge Function must independently inspect the exact staged object and pass
-- verified metadata. This RPC checks it against expected metadata atomically.
create or replace function private.telegram_job_complete(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_actual_size bigint, p_actual_sha256 text, p_telegram_message_reference text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_actual_size is null or p_actual_sha256 is null
     or p_actual_size not between 0 and 2147483648
     or p_actual_sha256 !~ '^[0-9a-f]{64}$'
     or length(coalesce(p_telegram_message_reference,'')) > 200 then
    raise exception 'invalid completion metadata' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'succeeded', actual_size = p_actual_size,
         actual_sha256 = p_actual_sha256,
         telegram_message_reference = nullif(p_telegram_message_reference,''),
         completed_at = clock_timestamp(), updated_at = clock_timestamp(),
         lease_token_hash = null, lease_expires_at = null,
         device_id = null, error_code = null, sanitized_error = null
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and (j.expected_size is null or j.expected_size = p_actual_size)
     and (j.expected_sha256 is null or j.expected_sha256 = p_actual_sha256)
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_fail(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_error_code text, p_sanitized_error text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare v_delay integer;
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null
           else clock_timestamp() + (
             case j.attempt_count when 1 then interval '1 minute'
               when 2 then interval '5 minutes' when 3 then interval '15 minutes'
               when 4 then interval '30 minutes' else interval '60 minutes' end
           ) + (random() * interval '15 seconds') end,
         error_code = case when coalesce(p_error_code,'') ~ '^[a-z0-9_]{1,64}$' then p_error_code else 'worker_error' end,
         sanitized_error = left(regexp_replace(coalesce(p_sanitized_error,''), '[[:cntrl:]]', ' ', 'g'), 500),
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_revoke_device(
  p_owner_uid text, p_device_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices d
     set status = 'revoked', revoked_at = clock_timestamp()
   where d.id = p_device_id and d.owner_uid = p_owner_uid and d.status = 'active';
  if not found then return false; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         error_code = 'device_revoked', updated_at = clock_timestamp()
   where j.device_id = p_device_id and j.status in ('leased','running');
  return true;
end;
$$;

create or replace function private.telegram_cancel_job(
  p_owner_uid text, p_job_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'cancelled', device_id = null, lease_token_hash = null,
         lease_expires_at = null, next_attempt_at = null,
         error_code = 'cancelled_by_owner', updated_at = clock_timestamp()
   where j.id = p_job_id and j.owner_uid = p_owner_uid
     and j.status in ('queued','retry_wait','leased','running');
  return found;
end;
$$;

-- Default-deny: only the trusted Edge Function service role may execute RPCs.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as signature
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname like 'telegram\_%' escape '\'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.signature);
    execute format('grant execute on function %s to service_role', r.signature);
  end loop;
end;
$$;

commit;

     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid lease request' using errcode = '22023';
  end if;

  select d.owner_uid into v_owner
  from public.pixel_forge_telegram_worker_devices d
  where d.id = p_device_id and d.status = 'active' and d.revoked_at is null
  for update;
  if v_owner is null then raise exception 'worker unavailable' using errcode = '28000'; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         error_code = case when j.attempt_count >= j.max_attempts then 'lease_expired_max_attempts' else j.error_code end,
         updated_at = clock_timestamp()
   where j.owner_uid = v_owner and j.status in ('leased','running')
     and j.lease_expires_at <= clock_timestamp();

  -- Serialize claims across all devices belonging to the same account so two
  -- simultaneous workers cannot both pass the account-wide concurrency check.
  perform pg_advisory_xact_lock(hashtextextended(v_owner, 0));

  select count(*) into v_count
  from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = v_owner and j.status in ('leased','running')
    and j.lease_expires_at > clock_timestamp();
  if v_count >= 2 then return; end if;

  return query
  with candidate as (
    select j.id
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = v_owner and j.status in ('queued','retry_wait')
      and (j.next_attempt_at is null or j.next_attempt_at <= clock_timestamp())
      and j.attempt_count < j.max_attempts
    order by j.created_at
    for update skip locked
    limit 1
  )
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'leased', device_id = p_device_id,
         lease_token_hash = p_lease_token_hash,
         lease_expires_at = p_lease_expires_at,
         attempt_count = j.attempt_count + 1,
         heartbeat_at = null, updated_at = clock_timestamp()
    from candidate c
   where j.id = c.id
  returning j.id, j.owner_uid, j.operation, j.document_id,
            j.staging_object_path, j.expected_size, j.expected_sha256,
            j.attempt_count, j.lease_expires_at;
end;
$$;

create or replace function private.telegram_job_start(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'running', updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'leased' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_progress(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_progress_bytes bigint, p_lease_expires_at timestamptz
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_progress_bytes is null or p_lease_expires_at is null
     or p_progress_bytes < 0
     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid progress update' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set progress_bytes = p_progress_bytes, heartbeat_at = clock_timestamp(),
         lease_expires_at = p_lease_expires_at, updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and p_progress_bytes >= j.progress_bytes
     and (j.heartbeat_at is null or j.heartbeat_at <= clock_timestamp() - interval '30 seconds')
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

-- The Edge Function must independently inspect the exact staged object and pass
-- verified metadata. This RPC checks it against expected metadata atomically.
create or replace function private.telegram_job_complete(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_actual_size bigint, p_actual_sha256 text, p_telegram_message_reference text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_actual_size is null or p_actual_sha256 is null
     or p_actual_size not between 0 and 2147483648
     or p_actual_sha256 !~ '^[0-9a-f]{64}$'
     or length(coalesce(p_telegram_message_reference,'')) > 200 then
    raise exception 'invalid completion metadata' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'succeeded', actual_size = p_actual_size,
         actual_sha256 = p_actual_sha256,
         telegram_message_reference = nullif(p_telegram_message_reference,''),
         completed_at = clock_timestamp(), updated_at = clock_timestamp(),
         lease_token_hash = null, lease_expires_at = null,
         device_id = null, error_code = null, sanitized_error = null
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and (j.expected_size is null or j.expected_size = p_actual_size)
     and (j.expected_sha256 is null or j.expected_sha256 = p_actual_sha256)
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_fail(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_error_code text, p_sanitized_error text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare v_delay integer;
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null
           else clock_timestamp() + (
             case j.attempt_count when 1 then interval '1 minute'
               when 2 then interval '5 minutes' when 3 then interval '15 minutes'
               when 4 then interval '30 minutes' else interval '60 minutes' end
           ) + (random() * interval '15 seconds') end,
         error_code = case when coalesce(p_error_code,'') ~ '^[a-z0-9_]{1,64}$' then p_error_code else 'worker_error' end,
         sanitized_error = left(regexp_replace(coalesce(p_sanitized_error,''), '[[:cntrl:]]', ' ', 'g'), 500),
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_revoke_device(
  p_owner_uid text, p_device_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices d
     set status = 'revoked', revoked_at = clock_timestamp()
   where d.id = p_device_id and d.owner_uid = p_owner_uid and d.status = 'active';
  if not found then return false; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         error_code = 'device_revoked', updated_at = clock_timestamp()
   where j.device_id = p_device_id and j.status in ('leased','running');
  return true;
end;
$$;

create or replace function private.telegram_cancel_job(
  p_owner_uid text, p_job_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'cancelled', device_id = null, lease_token_hash = null,
         lease_expires_at = null, next_attempt_at = null,
         error_code = 'cancelled_by_owner', updated_at = clock_timestamp()
   where j.id = p_job_id and j.owner_uid = p_owner_uid
     and j.status in ('queued','retry_wait','leased','running');
  return found;
end;
$$;

-- Default-deny: only the trusted Edge Function service role may execute RPCs.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as signature
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname like 'telegram\_%' escape '\'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.signature);
    execute format('grant execute on function %s to service_role', r.signature);
  end loop;
end;
$$;

commit;

     or p_token_hash !~ '^[0-9a-f]{64}
     or length(btrim(coalesce(p_device_label,''))) not between 1 and 80 then
    raise exception 'invalid pairing request' using errcode = '22023';
  end if;

  update public.pixel_forge_telegram_pairing_challenges c
     set consumed_at = clock_timestamp()
   where c.challenge_hash = p_challenge_hash
     and c.consumed_at is null
     and c.expires_at > clock_timestamp()
  returning c.owner_uid into v_owner;
  if v_owner is null then
    raise exception 'pairing challenge invalid or already used' using errcode = '28000';
  end if;

  insert into public.pixel_forge_telegram_worker_devices
    (owner_uid, label, token_hash, app_version, last_seen_at)
  values (v_owner, btrim(p_device_label), p_token_hash,
          nullif(left(coalesce(p_app_version,''),40),''), clock_timestamp())
  returning id, scopes into v_device, v_scopes;
  return query select v_device, v_owner, v_scopes;
end;
$$;

-- Worker authentication lookup. Edge Function must hash the presented bearer
-- token and must never log it or return token_hash to the client.
create or replace function private.telegram_authenticate_worker(p_token_hash text)
returns table(device_id uuid, owner_uid text, scopes text[], app_version text)
language sql security definer set search_path = ''
as $$
  select d.id, d.owner_uid, d.scopes, d.app_version
  from public.pixel_forge_telegram_worker_devices d
  where p_token_hash ~ '^[0-9a-f]{64}$'
    and d.token_hash = p_token_hash and d.status = 'active'
    and d.revoked_at is null
  limit 1;
$$;

create or replace function private.telegram_device_heartbeat(
  p_device_id uuid, p_app_version text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices
     set last_seen_at = clock_timestamp(),
         app_version = coalesce(nullif(left(coalesce(p_app_version,''),40),''), app_version)
   where id = p_device_id and status = 'active' and revoked_at is null;
  return found;
end;
$$;

-- Admin gateway: idempotent job creation. p_staging_object_path must be generated
-- by the trusted Edge Function, never accepted from browser input.
create or replace function private.telegram_create_job(
  p_owner_uid text, p_operation text, p_idempotency_key text,
  p_staging_object_path text, p_document_id uuid default null,
  p_expected_size bigint default null, p_expected_sha256 text default null
) returns table(job_id uuid, job_status text, was_created boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_status text; v_created boolean := false;
begin
  if nullif(btrim(p_owner_uid),'') is null
     or p_operation is null or p_idempotency_key is null or p_staging_object_path is null
     or p_operation not in ('upload','download')
     or length(btrim(coalesce(p_idempotency_key,''))) not between 16 and 128
     or nullif(btrim(coalesce(p_staging_object_path,'')),'') is null
     or (p_expected_size is not null and p_expected_size not between 0 and 2147483648)
     or (p_expected_sha256 is not null and p_expected_sha256 !~ '^[0-9a-f]{64}$') then
    raise exception 'invalid Telegram job request' using errcode = '22023';
  end if;

  insert into public.pixel_forge_telegram_storage_jobs
    (owner_uid, operation, idempotency_key, staging_object_path,
     document_id, expected_size, expected_sha256)
  values
    (p_owner_uid, p_operation, p_idempotency_key, p_staging_object_path,
     p_document_id, p_expected_size, p_expected_sha256)
  on conflict (owner_uid, provider, operation, idempotency_key) do nothing
  returning id, status into v_id, v_status;

  if v_id is not null then
    v_created := true;
  else
    select j.id, j.status into v_id, v_status
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = p_owner_uid and j.provider = 'telegram'
      and j.operation = p_operation and j.idempotency_key = p_idempotency_key;
    if exists (
      select 1 from public.pixel_forge_telegram_storage_jobs j
      where j.id = v_id and (
        j.staging_object_path is distinct from p_staging_object_path
        or j.document_id is distinct from p_document_id
        or j.expected_size is distinct from p_expected_size
        or j.expected_sha256 is distinct from p_expected_sha256
      )
    ) then
      raise exception 'idempotency key reused with different job parameters' using errcode = '22023';
    end if;
  end if;
  return query select v_id, v_status, v_created;
end;
$$;

-- Claim uses one UPDATE ... FROM a FOR UPDATE SKIP LOCKED candidate. Expired
-- leases are made retryable first; heartbeat alone never extends a lease.
create or replace function private.telegram_claim_job(
  p_device_id uuid, p_lease_token_hash text, p_lease_expires_at timestamptz
) returns table(
  job_id uuid, owner_uid text, operation text, document_id uuid,
  staging_object_path text, expected_size bigint, expected_sha256 text,
  attempt_count integer, lease_expires_at timestamptz
)
language plpgsql security definer set search_path = ''
as $$
declare v_owner text; v_count integer;
begin
  if p_lease_token_hash is null or p_lease_expires_at is null
     or p_lease_token_hash !~ '^[0-9a-f]{64} clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid lease request' using errcode = '22023';
  end if;

  select d.owner_uid into v_owner
  from public.pixel_forge_telegram_worker_devices d
  where d.id = p_device_id and d.status = 'active' and d.revoked_at is null
  for update;
  if v_owner is null then raise exception 'worker unavailable' using errcode = '28000'; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         error_code = case when j.attempt_count >= j.max_attempts then 'lease_expired_max_attempts' else j.error_code end,
         updated_at = clock_timestamp()
   where j.owner_uid = v_owner and j.status in ('leased','running')
     and j.lease_expires_at <= clock_timestamp();

  -- Serialize claims across all devices belonging to the same account so two
  -- simultaneous workers cannot both pass the account-wide concurrency check.
  perform pg_advisory_xact_lock(hashtextextended(v_owner, 0));

  select count(*) into v_count
  from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = v_owner and j.status in ('leased','running')
    and j.lease_expires_at > clock_timestamp();
  if v_count >= 2 then return; end if;

  return query
  with candidate as (
    select j.id
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = v_owner and j.status in ('queued','retry_wait')
      and (j.next_attempt_at is null or j.next_attempt_at <= clock_timestamp())
      and j.attempt_count < j.max_attempts
    order by j.created_at
    for update skip locked
    limit 1
  )
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'leased', device_id = p_device_id,
         lease_token_hash = p_lease_token_hash,
         lease_expires_at = p_lease_expires_at,
         attempt_count = j.attempt_count + 1,
         heartbeat_at = null, updated_at = clock_timestamp()
    from candidate c
   where j.id = c.id
  returning j.id, j.owner_uid, j.operation, j.document_id,
            j.staging_object_path, j.expected_size, j.expected_sha256,
            j.attempt_count, j.lease_expires_at;
end;
$$;

create or replace function private.telegram_job_start(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'running', updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'leased' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_progress(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_progress_bytes bigint, p_lease_expires_at timestamptz
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_progress_bytes is null or p_lease_expires_at is null
     or p_progress_bytes < 0
     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid progress update' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set progress_bytes = p_progress_bytes, heartbeat_at = clock_timestamp(),
         lease_expires_at = p_lease_expires_at, updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and p_progress_bytes >= j.progress_bytes
     and (j.heartbeat_at is null or j.heartbeat_at <= clock_timestamp() - interval '30 seconds')
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

-- The Edge Function must independently inspect the exact staged object and pass
-- verified metadata. This RPC checks it against expected metadata atomically.
create or replace function private.telegram_job_complete(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_actual_size bigint, p_actual_sha256 text, p_telegram_message_reference text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_actual_size is null or p_actual_sha256 is null
     or p_actual_size not between 0 and 2147483648
     or p_actual_sha256 !~ '^[0-9a-f]{64}$'
     or length(coalesce(p_telegram_message_reference,'')) > 200 then
    raise exception 'invalid completion metadata' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'succeeded', actual_size = p_actual_size,
         actual_sha256 = p_actual_sha256,
         telegram_message_reference = nullif(p_telegram_message_reference,''),
         completed_at = clock_timestamp(), updated_at = clock_timestamp(),
         lease_token_hash = null, lease_expires_at = null,
         device_id = null, error_code = null, sanitized_error = null
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and (j.expected_size is null or j.expected_size = p_actual_size)
     and (j.expected_sha256 is null or j.expected_sha256 = p_actual_sha256)
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_fail(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_error_code text, p_sanitized_error text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare v_delay integer;
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null
           else clock_timestamp() + (
             case j.attempt_count when 1 then interval '1 minute'
               when 2 then interval '5 minutes' when 3 then interval '15 minutes'
               when 4 then interval '30 minutes' else interval '60 minutes' end
           ) + (random() * interval '15 seconds') end,
         error_code = case when coalesce(p_error_code,'') ~ '^[a-z0-9_]{1,64}$' then p_error_code else 'worker_error' end,
         sanitized_error = left(regexp_replace(coalesce(p_sanitized_error,''), '[[:cntrl:]]', ' ', 'g'), 500),
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_revoke_device(
  p_owner_uid text, p_device_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices d
     set status = 'revoked', revoked_at = clock_timestamp()
   where d.id = p_device_id and d.owner_uid = p_owner_uid and d.status = 'active';
  if not found then return false; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         error_code = 'device_revoked', updated_at = clock_timestamp()
   where j.device_id = p_device_id and j.status in ('leased','running');
  return true;
end;
$$;

create or replace function private.telegram_cancel_job(
  p_owner_uid text, p_job_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'cancelled', device_id = null, lease_token_hash = null,
         lease_expires_at = null, next_attempt_at = null,
         error_code = 'cancelled_by_owner', updated_at = clock_timestamp()
   where j.id = p_job_id and j.owner_uid = p_owner_uid
     and j.status in ('queued','retry_wait','leased','running');
  return found;
end;
$$;

-- Default-deny: only the trusted Edge Function service role may execute RPCs.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as signature
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname like 'telegram\_%' escape '\'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.signature);
    execute format('grant execute on function %s to service_role', r.signature);
  end loop;
end;
$$;

commit;

     or length(btrim(coalesce(p_device_label,''))) not between 1 and 80 then
    raise exception 'invalid pairing request' using errcode = '22023';
  end if;

  update public.pixel_forge_telegram_pairing_challenges c
     set consumed_at = clock_timestamp()
   where c.challenge_hash = p_challenge_hash
     and c.consumed_at is null
     and c.expires_at > clock_timestamp()
  returning c.owner_uid into v_owner;
  if v_owner is null then
    raise exception 'pairing challenge invalid or already used' using errcode = '28000';
  end if;

  insert into public.pixel_forge_telegram_worker_devices
    (owner_uid, label, token_hash, app_version, last_seen_at)
  values (v_owner, btrim(p_device_label), p_token_hash,
          nullif(left(coalesce(p_app_version,''),40),''), clock_timestamp())
  returning id, scopes into v_device, v_scopes;
  return query select v_device, v_owner, v_scopes;
end;
$$;

-- Worker authentication lookup. Edge Function must hash the presented bearer
-- token and must never log it or return token_hash to the client.
create or replace function private.telegram_authenticate_worker(p_token_hash text)
returns table(device_id uuid, owner_uid text, scopes text[], app_version text)
language sql security definer set search_path = ''
as $$
  select d.id, d.owner_uid, d.scopes, d.app_version
  from public.pixel_forge_telegram_worker_devices d
  where p_token_hash ~ '^[0-9a-f]{64}$'
    and d.token_hash = p_token_hash and d.status = 'active'
    and d.revoked_at is null
  limit 1;
$$;

create or replace function private.telegram_device_heartbeat(
  p_device_id uuid, p_app_version text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices
     set last_seen_at = clock_timestamp(),
         app_version = coalesce(nullif(left(coalesce(p_app_version,''),40),''), app_version)
   where id = p_device_id and status = 'active' and revoked_at is null;
  return found;
end;
$$;

-- Admin gateway: idempotent job creation. p_staging_object_path must be generated
-- by the trusted Edge Function, never accepted from browser input.
create or replace function private.telegram_create_job(
  p_owner_uid text, p_operation text, p_idempotency_key text,
  p_staging_object_path text, p_document_id uuid default null,
  p_expected_size bigint default null, p_expected_sha256 text default null
) returns table(job_id uuid, job_status text, was_created boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_id uuid; v_status text; v_created boolean := false;
begin
  if nullif(btrim(p_owner_uid),'') is null
     or p_operation is null or p_idempotency_key is null or p_staging_object_path is null
     or p_operation not in ('upload','download')
     or length(btrim(coalesce(p_idempotency_key,''))) not between 16 and 128
     or nullif(btrim(coalesce(p_staging_object_path,'')),'') is null
     or (p_expected_size is not null and p_expected_size not between 0 and 2147483648)
     or (p_expected_sha256 is not null and p_expected_sha256 !~ '^[0-9a-f]{64}$') then
    raise exception 'invalid Telegram job request' using errcode = '22023';
  end if;

  insert into public.pixel_forge_telegram_storage_jobs
    (owner_uid, operation, idempotency_key, staging_object_path,
     document_id, expected_size, expected_sha256)
  values
    (p_owner_uid, p_operation, p_idempotency_key, p_staging_object_path,
     p_document_id, p_expected_size, p_expected_sha256)
  on conflict (owner_uid, provider, operation, idempotency_key) do nothing
  returning id, status into v_id, v_status;

  if v_id is not null then
    v_created := true;
  else
    select j.id, j.status into v_id, v_status
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = p_owner_uid and j.provider = 'telegram'
      and j.operation = p_operation and j.idempotency_key = p_idempotency_key;
    if exists (
      select 1 from public.pixel_forge_telegram_storage_jobs j
      where j.id = v_id and (
        j.staging_object_path is distinct from p_staging_object_path
        or j.document_id is distinct from p_document_id
        or j.expected_size is distinct from p_expected_size
        or j.expected_sha256 is distinct from p_expected_sha256
      )
    ) then
      raise exception 'idempotency key reused with different job parameters' using errcode = '22023';
    end if;
  end if;
  return query select v_id, v_status, v_created;
end;
$$;

-- Claim uses one UPDATE ... FROM a FOR UPDATE SKIP LOCKED candidate. Expired
-- leases are made retryable first; heartbeat alone never extends a lease.
create or replace function private.telegram_claim_job(
  p_device_id uuid, p_lease_token_hash text, p_lease_expires_at timestamptz
) returns table(
  job_id uuid, owner_uid text, operation text, document_id uuid,
  staging_object_path text, expected_size bigint, expected_sha256 text,
  attempt_count integer, lease_expires_at timestamptz
)
language plpgsql security definer set search_path = ''
as $$
declare v_owner text; v_count integer;
begin
  if p_lease_token_hash is null or p_lease_expires_at is null
     or p_lease_token_hash !~ '^[0-9a-f]{64} clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid lease request' using errcode = '22023';
  end if;

  select d.owner_uid into v_owner
  from public.pixel_forge_telegram_worker_devices d
  where d.id = p_device_id and d.status = 'active' and d.revoked_at is null
  for update;
  if v_owner is null then raise exception 'worker unavailable' using errcode = '28000'; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         error_code = case when j.attempt_count >= j.max_attempts then 'lease_expired_max_attempts' else j.error_code end,
         updated_at = clock_timestamp()
   where j.owner_uid = v_owner and j.status in ('leased','running')
     and j.lease_expires_at <= clock_timestamp();

  -- Serialize claims across all devices belonging to the same account so two
  -- simultaneous workers cannot both pass the account-wide concurrency check.
  perform pg_advisory_xact_lock(hashtextextended(v_owner, 0));

  select count(*) into v_count
  from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = v_owner and j.status in ('leased','running')
    and j.lease_expires_at > clock_timestamp();
  if v_count >= 2 then return; end if;

  return query
  with candidate as (
    select j.id
    from public.pixel_forge_telegram_storage_jobs j
    where j.owner_uid = v_owner and j.status in ('queued','retry_wait')
      and (j.next_attempt_at is null or j.next_attempt_at <= clock_timestamp())
      and j.attempt_count < j.max_attempts
    order by j.created_at
    for update skip locked
    limit 1
  )
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'leased', device_id = p_device_id,
         lease_token_hash = p_lease_token_hash,
         lease_expires_at = p_lease_expires_at,
         attempt_count = j.attempt_count + 1,
         heartbeat_at = null, updated_at = clock_timestamp()
    from candidate c
   where j.id = c.id
  returning j.id, j.owner_uid, j.operation, j.document_id,
            j.staging_object_path, j.expected_size, j.expected_sha256,
            j.attempt_count, j.lease_expires_at;
end;
$$;

create or replace function private.telegram_job_start(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'running', updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'leased' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_progress(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_progress_bytes bigint, p_lease_expires_at timestamptz
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_progress_bytes is null or p_lease_expires_at is null
     or p_progress_bytes < 0
     or p_lease_expires_at <= clock_timestamp()
     or p_lease_expires_at > clock_timestamp() + interval '10 minutes' then
    raise exception 'invalid progress update' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set progress_bytes = p_progress_bytes, heartbeat_at = clock_timestamp(),
         lease_expires_at = p_lease_expires_at, updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and p_progress_bytes >= j.progress_bytes
     and (j.heartbeat_at is null or j.heartbeat_at <= clock_timestamp() - interval '30 seconds')
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

-- The Edge Function must independently inspect the exact staged object and pass
-- verified metadata. This RPC checks it against expected metadata atomically.
create or replace function private.telegram_job_complete(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_actual_size bigint, p_actual_sha256 text, p_telegram_message_reference text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  if p_actual_size is null or p_actual_sha256 is null
     or p_actual_size not between 0 and 2147483648
     or p_actual_sha256 !~ '^[0-9a-f]{64}$'
     or length(coalesce(p_telegram_message_reference,'')) > 200 then
    raise exception 'invalid completion metadata' using errcode = '22023';
  end if;
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'succeeded', actual_size = p_actual_size,
         actual_sha256 = p_actual_sha256,
         telegram_message_reference = nullif(p_telegram_message_reference,''),
         completed_at = clock_timestamp(), updated_at = clock_timestamp(),
         lease_token_hash = null, lease_expires_at = null,
         device_id = null, error_code = null, sanitized_error = null
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and (j.expected_size is null or j.expected_size = p_actual_size)
     and (j.expected_sha256 is null or j.expected_sha256 = p_actual_sha256)
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_job_fail(
  p_job_id uuid, p_device_id uuid, p_lease_token_hash text,
  p_error_code text, p_sanitized_error text
) returns boolean
language plpgsql security definer set search_path = ''
as $$
declare v_delay integer;
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null
           else clock_timestamp() + (
             case j.attempt_count when 1 then interval '1 minute'
               when 2 then interval '5 minutes' when 3 then interval '15 minutes'
               when 4 then interval '30 minutes' else interval '60 minutes' end
           ) + (random() * interval '15 seconds') end,
         error_code = case when coalesce(p_error_code,'') ~ '^[a-z0-9_]{1,64}$' then p_error_code else 'worker_error' end,
         sanitized_error = left(regexp_replace(coalesce(p_sanitized_error,''), '[[:cntrl:]]', ' ', 'g'), 500),
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         updated_at = clock_timestamp()
   where j.id = p_job_id and j.device_id = p_device_id
     and j.lease_token_hash = p_lease_token_hash
     and j.status = 'running' and j.lease_expires_at > clock_timestamp()
     and exists (select 1 from public.pixel_forge_telegram_worker_devices d
       where d.id = p_device_id and d.status = 'active' and d.revoked_at is null);
  return found;
end;
$$;

create or replace function private.telegram_revoke_device(
  p_owner_uid text, p_device_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_worker_devices d
     set status = 'revoked', revoked_at = clock_timestamp()
   where d.id = p_device_id and d.owner_uid = p_owner_uid and d.status = 'active';
  if not found then return false; end if;

  update public.pixel_forge_telegram_storage_jobs j
     set status = case when j.attempt_count >= j.max_attempts then 'failed' else 'retry_wait' end,
         next_attempt_at = case when j.attempt_count >= j.max_attempts then null else clock_timestamp() end,
         device_id = null, lease_token_hash = null, lease_expires_at = null,
         error_code = 'device_revoked', updated_at = clock_timestamp()
   where j.device_id = p_device_id and j.status in ('leased','running');
  return true;
end;
$$;

create or replace function private.telegram_cancel_job(
  p_owner_uid text, p_job_id uuid
) returns boolean
language plpgsql security definer set search_path = ''
as $$
begin
  update public.pixel_forge_telegram_storage_jobs j
     set status = 'cancelled', device_id = null, lease_token_hash = null,
         lease_expires_at = null, next_attempt_at = null,
         error_code = 'cancelled_by_owner', updated_at = clock_timestamp()
   where j.id = p_job_id and j.owner_uid = p_owner_uid
     and j.status in ('queued','retry_wait','leased','running');
  return found;
end;
$$;

-- Default-deny: only the trusted Edge Function service role may execute RPCs.
do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as signature
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'private' and p.proname like 'telegram\_%' escape '\'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', r.signature);
    execute format('grant execute on function %s to service_role', r.signature);
  end loop;
end;
$$;

commit;
