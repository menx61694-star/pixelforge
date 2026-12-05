-- pgTAP checks for the additive Telegram worker foundation.
-- Run after applying supabase/telegram-worker-foundation.sql to a LOCAL test DB:
--   supabase test db supabase/tests/telegram-worker-foundation.test.sql
-- This test is read-only and rolls back its transaction.

begin;
select plan(15);

select has_table('public', 'pixel_forge_telegram_worker_devices',
  'Telegram worker device registry exists');
select has_table('public', 'pixel_forge_telegram_pairing_challenges',
  'Telegram pairing challenge table exists');
select has_table('public', 'pixel_forge_telegram_storage_jobs',
  'Telegram storage jobs table exists');

select ok(
  (select relrowsecurity from pg_class where oid = 'public.pixel_forge_telegram_worker_devices'::regclass),
  'RLS is enabled on worker devices'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'public.pixel_forge_telegram_pairing_challenges'::regclass),
  'RLS is enabled on pairing challenges'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'public.pixel_forge_telegram_storage_jobs'::regclass),
  'RLS is enabled on storage jobs'
);

select ok(
  not has_table_privilege('anon', 'public.pixel_forge_telegram_worker_devices', 'SELECT')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_worker_devices', 'INSERT')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_worker_devices', 'UPDATE')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_worker_devices', 'DELETE'),
  'anon has no direct worker device privileges'
);
select ok(
  not has_table_privilege('authenticated', 'public.pixel_forge_telegram_worker_devices', 'SELECT')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_worker_devices', 'INSERT')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_worker_devices', 'UPDATE')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_worker_devices', 'DELETE'),
  'authenticated has no direct worker device privileges'
);
select ok(
  not has_table_privilege('anon', 'public.pixel_forge_telegram_pairing_challenges', 'SELECT')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_pairing_challenges', 'INSERT')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_pairing_challenges', 'UPDATE')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_pairing_challenges', 'DELETE'),
  'anon has no direct pairing challenge privileges'
);
select ok(
  not has_table_privilege('authenticated', 'public.pixel_forge_telegram_pairing_challenges', 'SELECT')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_pairing_challenges', 'INSERT')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_pairing_challenges', 'UPDATE')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_pairing_challenges', 'DELETE'),
  'authenticated has no direct pairing challenge privileges'
);
select ok(
  not has_table_privilege('anon', 'public.pixel_forge_telegram_storage_jobs', 'SELECT')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_storage_jobs', 'INSERT')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_storage_jobs', 'UPDATE')
  and not has_table_privilege('anon', 'public.pixel_forge_telegram_storage_jobs', 'DELETE'),
  'anon has no direct Telegram job privileges'
);
select ok(
  not has_table_privilege('authenticated', 'public.pixel_forge_telegram_storage_jobs', 'SELECT')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_storage_jobs', 'INSERT')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_storage_jobs', 'UPDATE')
  and not has_table_privilege('authenticated', 'public.pixel_forge_telegram_storage_jobs', 'DELETE'),
  'authenticated has no direct Telegram job privileges'
);

select ok(
  has_table_privilege('service_role', 'public.pixel_forge_telegram_worker_devices', 'SELECT,INSERT,UPDATE,DELETE'),
  'service_role has required worker device access'
);
select ok(
  has_table_privilege('service_role', 'public.pixel_forge_telegram_pairing_challenges', 'SELECT,INSERT,UPDATE,DELETE'),
  'service_role has required pairing challenge access'
);
select ok(
  has_table_privilege('service_role', 'public.pixel_forge_telegram_storage_jobs', 'SELECT,INSERT,UPDATE,DELETE'),
  'service_role has required Telegram job access'
);

select * from finish();
rollback;
