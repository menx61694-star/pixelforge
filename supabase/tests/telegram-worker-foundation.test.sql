-- pgTAP checks for the additive Telegram worker foundation.
-- Run after applying supabase/telegram-worker-foundation.sql to a LOCAL test DB:
--   supabase test db supabase/tests/telegram-worker-foundation.test.sql
-- This test is read-only and rolls back its transaction.

begin;
select plan(14);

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
  not has_table_privilege('anon', 'public.pixel_forge_telegram_worker_devices', 'SELECT'),
  'anon cannot read worker devices'
);
select ok(
  not has_table_privilege('authenticated', 'public.pixel_forge_telegram_worker_devices', 'SELECT'),
  'authenticated cannot read worker devices'
);
select ok(
  not has_table_privilege('anon', 'public.pixel_forge_telegram_pairing_challenges', 'SELECT'),
  'anon cannot read pairing challenges'
);
select ok(
  not has_table_privilege('authenticated', 'public.pixel_forge_telegram_pairing_challenges', 'SELECT'),
  'authenticated cannot read pairing challenges'
);
select ok(
  not has_table_privilege('anon', 'public.pixel_forge_telegram_storage_jobs', 'SELECT'),
  'anon cannot read Telegram jobs'
);
select ok(
  not has_table_privilege('authenticated', 'public.pixel_forge_telegram_storage_jobs', 'SELECT'),
  'authenticated cannot read Telegram jobs'
);

select ok(
  has_table_privilege('service_role', 'public.pixel_forge_telegram_worker_devices', 'SELECT,INSERT,UPDATE,DELETE'),
  'service_role has required worker device access'
);
select ok(
  has_table_privilege('service_role', 'public.pixel_forge_telegram_storage_jobs', 'SELECT,INSERT,UPDATE,DELETE'),
  'service_role has required Telegram job access'
);

select * from finish();
rollback;
