-- Behavioral tests for Telegram worker RPCs.
-- Runs on the disposable local Supabase stack only.
-- Exercises one-time pairing, owner binding, idempotency, leases, retry ceiling,
-- progress monotonicity, completion integrity, cancellation and revocation.

begin;
select plan(17);

create temporary table telegram_test_ctx (
  owner_a text not null,
  owner_b text not null,
  challenge_hash text not null,
  token_hash text not null,
  lease_hash text not null,
  device_a uuid,
  device_b uuid,
  job_a uuid,
  job_b uuid,
  retry_job uuid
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

insert into telegram_test_ctx(device_a)
select p.device_id
from telegram_test_ctx c
cross join lateral private.telegram_consume_pairing_challenge(
  c.challenge_hash, 'pgTAP device A', c.token_hash, 'test'
) p;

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
insert into telegram_test_ctx(job_a)
select j.job_id
from telegram_test_ctx c
cross join lateral private.telegram_create_job(
  c.owner_a, 'upload', 'pgTAP-idempotency-key-01',
  'telegram-staging/pgTAP-a', null, 32768, repeat('f',64)
) j;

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
  'idempotency key with changed parameters is rejected'
);

-- A different owner's job cannot be cancelled by owner A.
insert into telegram_test_ctx(job_b)
select j.job_id
from telegram_test_ctx c
cross join lateral private.telegram_create_job(
  c.owner_b, 'download', 'pgTAP-owner-b-job-01',
  'telegram-staging/pgTAP-b', null, null, null
) j;

select is(
  private.telegram_cancel_job(
    (select owner_a from telegram_test_ctx),
    (select job_b from telegram_test_ctx)
  ),
  false,
  'owner A cannot cancel owner B job'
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
insert into telegram_test_ctx(retry_job)
select j.job_id
from telegram_test_ctx c
cross join lateral private.telegram_create_job(
  c.owner_a, 'download', 'pgTAP-retry-ceiling-01',
  'telegram-staging/retry', null, null, null
) j;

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
