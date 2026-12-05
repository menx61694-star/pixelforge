-- Structural security tests for Telegram RPCs.
-- Run only after foundation + RPC draft migrations on a LOCAL Supabase stack:
--   supabase test db
-- This file performs catalog/privilege assertions only; behavior/race tests are
-- intentionally a separate gate before production deployment.

begin;
select plan(50);

select has_function('private','telegram_create_pairing_challenge',
  ARRAY['text', 'text', 'timestamp with time zone'],'pairing challenge RPC exists');
select has_function('private','telegram_consume_pairing_challenge',
  ARRAY['text', 'text', 'text', 'text'],'pairing consume RPC exists');
select has_function('private','telegram_authenticate_worker',
  ARRAY['text'],'worker authentication RPC exists');
select has_function('private','telegram_device_heartbeat',
  ARRAY['uuid', 'text'],'device heartbeat RPC exists');
select has_function('private','telegram_create_job',
  ARRAY['text', 'text', 'text', 'text', 'uuid', 'bigint', 'text'],'idempotent job creation RPC exists');
select has_function('private','telegram_claim_job',
  ARRAY['uuid', 'text', 'timestamp with time zone'],'atomic job claim RPC exists');
select has_function('private','telegram_job_start',
  ARRAY['uuid', 'uuid', 'text'],'job start RPC exists');
select has_function('private','telegram_job_progress',
  ARRAY['uuid', 'uuid', 'text', 'bigint', 'timestamp with time zone'],'job progress RPC exists');
select has_function('private','telegram_job_complete',
  ARRAY['uuid', 'uuid', 'text', 'bigint', 'text', 'text'],'job completion RPC exists');
select has_function('private','telegram_job_fail',
  ARRAY['uuid', 'uuid', 'text', 'text', 'text'],'job failure RPC exists');
select has_function('private','telegram_revoke_device',
  ARRAY['text', 'uuid'],'device revoke RPC exists');
select has_function('private','telegram_cancel_job',
  ARRAY['text', 'uuid'],'job cancellation RPC exists');

select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_create_pairing_challenge(text,text,timestamptz)'), 'EXECUTE'), 'service_role can execute pairing challenge');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_consume_pairing_challenge(text,text,text,text)'), 'EXECUTE'), 'service_role can execute pairing consume');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_authenticate_worker(text)'), 'EXECUTE'), 'service_role can authenticate workers');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_device_heartbeat(uuid,text)'), 'EXECUTE'), 'service_role can heartbeat devices');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_create_job(text,text,text,text,uuid,bigint,text)'), 'EXECUTE'), 'service_role can create jobs');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_claim_job(uuid,text,timestamptz)'), 'EXECUTE'), 'service_role can claim jobs');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_job_start(uuid,uuid,text)'), 'EXECUTE'), 'service_role can start jobs');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_job_progress(uuid,uuid,text,bigint,timestamptz)'), 'EXECUTE'), 'service_role can update progress');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_job_complete(uuid,uuid,text,bigint,text,text)'), 'EXECUTE'), 'service_role can complete jobs');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_job_fail(uuid,uuid,text,text,text)'), 'EXECUTE'), 'service_role can fail jobs');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_revoke_device(text,uuid)'), 'EXECUTE'), 'service_role can revoke devices');
select ok(has_function_privilege('service_role', to_regprocedure('private.telegram_cancel_job(text,uuid)'), 'EXECUTE'), 'service_role can cancel jobs');

select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_create_pairing_challenge(text,text,timestamptz)'), 'EXECUTE'), 'anon cannot execute pairing challenge');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_create_pairing_challenge(text,text,timestamptz)'), 'EXECUTE'), 'authenticated cannot execute pairing challenge');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_consume_pairing_challenge(text,text,text,text)'), 'EXECUTE'), 'anon cannot consume pairing challenge');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_consume_pairing_challenge(text,text,text,text)'), 'EXECUTE'), 'authenticated cannot consume pairing challenge');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_authenticate_worker(text)'), 'EXECUTE'), 'anon cannot authenticate worker');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_authenticate_worker(text)'), 'EXECUTE'), 'authenticated cannot authenticate worker');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_device_heartbeat(uuid,text)'), 'EXECUTE'), 'anon cannot heartbeat device');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_device_heartbeat(uuid,text)'), 'EXECUTE'), 'authenticated cannot heartbeat device');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_create_job(text,text,text,text,uuid,bigint,text)'), 'EXECUTE'), 'anon cannot create jobs');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_create_job(text,text,text,text,uuid,bigint,text)'), 'EXECUTE'), 'authenticated cannot create jobs');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_claim_job(uuid,text,timestamptz)'), 'EXECUTE'), 'anon cannot claim jobs');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_claim_job(uuid,text,timestamptz)'), 'EXECUTE'), 'authenticated cannot claim jobs');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_job_start(uuid,uuid,text)'), 'EXECUTE'), 'anon cannot start jobs');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_job_start(uuid,uuid,text)'), 'EXECUTE'), 'authenticated cannot start jobs');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_job_progress(uuid,uuid,text,bigint,timestamptz)'), 'EXECUTE'), 'anon cannot update progress');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_job_progress(uuid,uuid,text,bigint,timestamptz)'), 'EXECUTE'), 'authenticated cannot update progress');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_job_complete(uuid,uuid,text,bigint,text,text)'), 'EXECUTE'), 'anon cannot complete jobs');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_job_complete(uuid,uuid,text,bigint,text,text)'), 'EXECUTE'), 'authenticated cannot complete jobs');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_job_fail(uuid,uuid,text,text,text)'), 'EXECUTE'), 'anon cannot fail jobs');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_job_fail(uuid,uuid,text,text,text)'), 'EXECUTE'), 'authenticated cannot fail jobs');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_revoke_device(text,uuid)'), 'EXECUTE'), 'anon cannot revoke devices');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_revoke_device(text,uuid)'), 'EXECUTE'), 'authenticated cannot revoke devices');
select ok(not has_function_privilege('anon', to_regprocedure('private.telegram_cancel_job(text,uuid)'), 'EXECUTE'), 'anon cannot cancel jobs');
select ok(not has_function_privilege('authenticated', to_regprocedure('private.telegram_cancel_job(text,uuid)'), 'EXECUTE'), 'authenticated cannot cancel jobs');

select ok(
  (select count(*) = 12 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'private' and p.proname like 'telegram\\_%' escape '\\'
     and p.prosecdef),
  'all Telegram RPCs are SECURITY DEFINER'
);
select ok(
  (select count(*) = 12 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'private' and p.proname like 'telegram\\_%' escape '\\'
     and coalesce(p.proconfig, array[]::text[]) @> array['search_path=""']),
  'all Telegram RPCs pin an empty search_path'
);

select * from finish();
rollback;
