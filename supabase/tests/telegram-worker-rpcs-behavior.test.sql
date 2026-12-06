-- Behavioral tests for Telegram worker RPCs.
-- Runs on the disposable local Supabase stack only.
-- Exercises one-time pairing, owner binding, idempotency, leases, retry ceiling,
-- progress monotonicity, completion integrity, cancellation and revocation.

begin;
select plan(37);

create temporary table telegram_test_ctx (
  owner_a text,
  owner_b text,
  challenge_hash text,
  token_hash text,
  lease_hash text,
  device_a uuid,
  device_b uuid,
  job_a uuid,
  job_b uuid,
  retry_job uuid,
  heartbeat_job uuid,
  heartbeat_lease_expires_at timestamptz,
  expired_job uuid,
  revoke_job uuid
) on commit drop;

insert into telegram_test_ctx(owner_a, owner_b, challenge_hash, token_hash, lease_hash)
values (
  'pgTAP-owner-a', 'pgTAP-owner-b',
  repeat('a',64), repeat('b',64), repeat('c',64)
);

-- Pairing challenge is owner-bound and consumable exactly once.
select private.telegram_create_pairing_challenge(
  owner_a, challenge_hash, clock_timestamp() + interval '4 minutes'
) from telegram_test_ctx;

update telegram_test_ctx c
set device_a = (
  select p.device_id
  from private.telegram_consume_pairing_challenge(
    c.challenge_hash, 'pgTAP device A', c.token_hash, 'test'
  ) p
);

select is(
  (select d.owner_uid from public.pixel_forge_telegram_worker_devices d
   join telegram_test_ctx c on c.device_a = d.id),
  'pgTAP-owner-a',
  'pairing binds device to challenge owner'
);

select throws_ok(
  format(
    'select * from private.telegram_consume_pairing_challenge(%L,%L,%L,%L)',
    (select challenge_hash from telegram_test_ctx),
    'replay device',
    repeat('d',64),
    'test'
  ),
  '28000',
  'pairing challenge invalid or already used',
  'replayed pairing challenge is rejected'
);

-- A second owner/device proves that owner-scoped cancellation cannot cross accounts.
insert into public.pixel_forge_telegram_worker_devices(owner_uid,label,token_hash)
values ('pgTAP-owner-b','pgTAP device B',repeat('e',64))
returning id;

update telegram_test_ctx
set device_b = (
  select id from public.pixel_forge_telegram_worker_devices
  where owner_uid = 'pgTAP-owner-b' and token_hash = repeat('e',64)
);

select is(
  (select count(*)::integer
   from private.telegram_authenticate_worker((select token_hash from telegram_test_ctx))),
  1,
  'active worker token authenticates'
);

-- Idempotent create returns the same row; a changed payload under the same key fails.
update telegram_test_ctx c
set job_a = (
  select j.job_id
  from private.telegram_create_job(
    c.owner_a, 'upload', 'pgTAP-idempotency-key-01',
    'telegram-staging/pgTAP-a', null, 32768, repeat('f',64)
  ) j
);

select is(
  (select was_created
   from private.telegram_create_job(
     (select owner_a from telegram_test_ctx), 'upload', 'pgTAP-idempotency-key-01',
     'telegram-staging/pgTAP-a', null, 32768, repeat('f',64)
   )),
  false,
  'identical idempotency request reuses existing job'
);

select throws_ok(
  format(
    'select * from private.telegram_create_job(%L,%L,%L,%L,null,32769,%L)',
    (select owner_a from telegram_test_ctx), 'upload', 'pgTAP-idempotency-key-01',
    'telegram-staging/pgTAP-a', repeat('f',64)
  ),
  '22023',
  'idempotency key reused with different job parameters',
  'idempotency key with changed parameters is rejected'
);

-- A different owner's job cannot be cancelled by owner A.
update telegram_test_ctx c
set job_b = (
  select j.job_id
  from private.telegram_create_job(
    c.owner_b, 'download', 'pgTAP-owner-b-job-01',
    'telegram-staging/pgTAP-b', null, null, null
  ) j
);

select is(
  private.telegram_cancel_job(
    (select owner_a from telegram_test_ctx),
    (select job_b from telegram_test_ctx)
  ),
  false,
  'owner A cannot cancel owner B job'
);

select is(
  private.telegram_cancel_job(
    (select owner_b from telegram_test_ctx),
    (select job_b from telegram_test_ctx)
  ),
  true,
  'job owner can cancel their own job'
);

select is(
  (select j.status
   from public.pixel_forge_telegram_storage_jobs j
   where j.id = (select job_b from telegram_test_ctx)),
  'cancelled',
  'owner cancellation moves job to cancelled state'
);

-- Claim/start, reject stale/wrong lease, enforce monotonic progress and verify bytes/hash.
select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_a from telegram_test_ctx),
     (select lease_hash from telegram_test_ctx),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'eligible job is atomically claimed'
);

update telegram_test_ctx
set job_a = (
  select j.id from public.pixel_forge_telegram_storage_jobs j
  where j.owner_uid = 'pgTAP-owner-a'
    and j.idempotency_key = 'pgTAP-idempotency-key-01'
);

select is(
  private.telegram_job_start(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    repeat('9',64)
  ),
  false,
  'wrong lease secret cannot start a job'
);

select is(
  private.telegram_job_start(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    (select lease_hash from telegram_test_ctx)
  ),
  true,
  'current lease starts the job'
);

select is(
  private.telegram_job_progress(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    (select lease_hash from telegram_test_ctx),
    100,
    clock_timestamp() + interval '5 minutes'
  ),
  true,
  'current worker can report initial progress'
);

select is(
  private.telegram_job_progress(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    (select lease_hash from telegram_test_ctx),
    50,
    clock_timestamp() + interval '5 minutes'
  ),
  false,
  'progress cannot move backwards or bypass update throttle'
);

select is(
  private.telegram_job_complete(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    (select lease_hash from telegram_test_ctx),
    32768,
    repeat('0',64),
    'channel:message:1'
  ),
  false,
  'completion rejects a mismatched expected SHA-256'
);

select is(
  private.telegram_job_complete(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    (select lease_hash from telegram_test_ctx),
    32768,
    repeat('f',64),
    'channel:message:1'
  ),
  true,
  'completion accepts exact expected size and SHA-256'
);

select is(
  private.telegram_job_start(
    (select job_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    (select lease_hash from telegram_test_ctx)
  ),
  false,
  'completed job cannot be restarted with stale lease'
);

-- A one-attempt job becomes terminal after its first worker failure.
update telegram_test_ctx c
set retry_job = (
  select j.job_id
  from private.telegram_create_job(
    c.owner_a, 'download', 'pgTAP-retry-ceiling-01',
    'telegram-staging/retry', null, null, null
  ) j
);

update public.pixel_forge_telegram_storage_jobs
set max_attempts = 1
where id = (select retry_job from telegram_test_ctx);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_a from telegram_test_ctx),
     repeat('8',64),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'retry-ceiling job can be claimed once'
);

select private.telegram_job_start(
  (select retry_job from telegram_test_ctx),
  (select device_a from telegram_test_ctx),
  repeat('8',64)
);

select is(
  private.telegram_job_fail(
    (select retry_job from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    repeat('8',64),
    'test_failure',
    'expected test failure'
  ),
  true,
  'worker can fail a current running job'
);

select is(
  (select status from public.pixel_forge_telegram_storage_jobs
   where id = (select retry_job from telegram_test_ctx)),
  'failed',
  'job reaches terminal failed state at max attempts'
);

-- Expired leases are rejected and safely reclaimed with a fresh lease token.
update telegram_test_ctx c
set expired_job = (
  select j.job_id
  from private.telegram_create_job(
    c.owner_a, 'download', 'pgTAP-expired-lease-01',
    'telegram-staging/expired', null, null, null
  ) j
);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_a from telegram_test_ctx),
     repeat('6',64),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'expired-lease test job is initially claimed'
);

update public.pixel_forge_telegram_storage_jobs
set lease_expires_at = clock_timestamp() - interval '1 second'
where id = (select expired_job from telegram_test_ctx);

select is(
  private.telegram_job_start(
    (select expired_job from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    repeat('6',64)
  ),
  false,
  'worker cannot start a job after its lease expires'
);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_a from telegram_test_ctx),
     repeat('5',64),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'another claim reclaims the expired job'
);

select is(
  (select j.attempt_count
   from public.pixel_forge_telegram_storage_jobs j
   where j.id = (select expired_job from telegram_test_ctx)),
  2,
  'reclaimed job increments its attempt count'
);

select is(
  private.telegram_job_start(
    (select expired_job from telegram_test_ctx),
    (select device_a from telegram_test_ctx),
    repeat('6',64)
  ),
  false,
  'previous lease token is rejected after reclaim'
);

-- Device heartbeat must not extend or otherwise mutate a job lease.
update telegram_test_ctx c
set heartbeat_job = (
  select j.job_id
  from private.telegram_create_job(
    c.owner_a, 'download', 'pgTAP-heartbeat-lease-01',
    'telegram-staging/heartbeat', null, null, null
  ) j
);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_a from telegram_test_ctx),
     repeat('7',64),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'heartbeat test job is claimed'
);

update telegram_test_ctx c
set heartbeat_lease_expires_at = (
  select j.lease_expires_at
  from public.pixel_forge_telegram_storage_jobs j
  where j.id = c.heartbeat_job
);

select is(
  private.telegram_device_heartbeat(
    (select device_a from telegram_test_ctx),
    'pgTAP-heartbeat-test'
  ),
  true,
  'active device heartbeat succeeds'
);

select is(
  (select j.lease_expires_at
   from public.pixel_forge_telegram_storage_jobs j
   where j.id = (select heartbeat_job from telegram_test_ctx)),
  (select heartbeat_lease_expires_at from telegram_test_ctx),
  'device heartbeat does not renew the job lease'
);

-- Enforce the account-wide maximum of two active jobs.
select * from private.telegram_create_job(
  'pgTAP-owner-b', 'download', 'pgTAP-concurrency-cap-02',
  'telegram-staging/cap-02', null, null, null
);

select * from private.telegram_create_job(
  'pgTAP-owner-b', 'download', 'pgTAP-concurrency-cap-03',
  'telegram-staging/cap-03', null, null, null
);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_b from telegram_test_ctx),
     repeat('4',64),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'first account job can be claimed'
);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_b from telegram_test_ctx),
     repeat('3',64),
     clock_timestamp() + interval '5 minutes'
   )),
  1,
  'second account job can be claimed'
);

select is(
  (select count(*)::integer
   from private.telegram_claim_job(
     (select device_b from telegram_test_ctx),
     repeat('2',64),
     clock_timestamp() + interval '5 minutes'
   )),
  0,
  'third claim is blocked at two active account jobs'
);

-- Revocation must also release active jobs and invalidate the old lease.
update telegram_test_ctx c
set revoke_job = (
  select j.id
  from public.pixel_forge_telegram_storage_jobs j
  where j.device_id = c.device_b
    and j.lease_token_hash = repeat('4',64)
    and j.status = 'leased'
  order by j.created_at
  limit 1
);

select is(
  private.telegram_revoke_device(
    (select owner_b from telegram_test_ctx),
    (select device_b from telegram_test_ctx)
  ),
  true,
  'owner B can revoke their enrolled device'
);

select is(
  (select j.status
   from public.pixel_forge_telegram_storage_jobs j
   where j.id = (select revoke_job from telegram_test_ctx)),
  'retry_wait',
  'revocation releases active job back to retry queue'
);

select is(
  (select j.device_id is null
       and j.lease_token_hash is null
       and j.lease_expires_at is null
       and j.error_code = 'device_revoked'
   from public.pixel_forge_telegram_storage_jobs j
   where j.id = (select revoke_job from telegram_test_ctx)),
  true,
  'revocation clears device and lease credentials from active job'
);

select is(
  private.telegram_job_start(
    (select revoke_job from telegram_test_ctx),
    (select device_b from telegram_test_ctx),
    repeat('4',64)
  ),
  false,
  'revoked device cannot mutate its formerly leased job'
);

select is(
  (select count(*)::integer
   from private.telegram_authenticate_worker(repeat('e',64))),
  0,
  'revoked device B token no longer authenticates'
);

-- Revocation invalidates authentication and heartbeat.
select is(
  private.telegram_revoke_device(
    (select owner_a from telegram_test_ctx),
    (select device_a from telegram_test_ctx)
  ),
  true,
  'owner can revoke their enrolled device'
);

select is(
  (select count(*)::integer
   from private.telegram_authenticate_worker((select token_hash from telegram_test_ctx))),
  0,
  'revoked worker token no longer authenticates'
);

select * from finish();
rollback;
