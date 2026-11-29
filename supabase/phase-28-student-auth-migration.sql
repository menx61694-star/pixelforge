-- Phase 28: additive student identity migration for Supabase Auth.
-- Review and run manually in Supabase SQL Editor. This does not modify Firebase Auth users.
-- Existing uid values (Firebase UIDs) remain unchanged and remain the admin-facing student key.

begin;

alter table public.pixel_forge_students
  add column if not exists supabase_auth_uid uuid,
  add column if not exists phone text,
  add column if not exists legacy_firebase_uid text;

-- Existing student email may be absent for phone-only Supabase Auth accounts.
alter table public.pixel_forge_students
  alter column email drop not null;

-- Preserve the original Firebase UID explicitly before new Supabase identities are added.
update public.pixel_forge_students
set legacy_firebase_uid = uid
where legacy_firebase_uid is null;

-- Normalize legacy email values before enforcing case-insensitive uniqueness.
update public.pixel_forge_students
set email = lower(trim(email))
where email is not null;

-- Fail safely rather than creating an ambiguous email-to-legacy-profile mapping.
do $$
begin
  if exists (
    select lower(trim(email))
    from public.pixel_forge_students
    where email is not null and trim(email) <> ''
    group by lower(trim(email))
    having count(*) > 1
  ) then
    raise exception 'Duplicate student emails exist. Resolve duplicates before applying Phase 28.';
  end if;
end;
$$;

create unique index if not exists pixel_forge_students_supabase_auth_uid_uidx
  on public.pixel_forge_students (supabase_auth_uid)
  where supabase_auth_uid is not null;

create unique index if not exists pixel_forge_students_email_normalized_uidx
  on public.pixel_forge_students (lower(trim(email)))
  where email is not null and trim(email) <> '';

create unique index if not exists pixel_forge_students_phone_uidx
  on public.pixel_forge_students (phone)
  where phone is not null;

alter table public.pixel_forge_students
  add constraint pixel_forge_students_supabase_auth_uid_fkey
  foreign key (supabase_auth_uid) references auth.users(id) on delete set null;

alter table public.pixel_forge_students
  add constraint pixel_forge_students_phone_e164_check
  check (phone is null or phone ~ '^\+[1-9][0-9]{7,14}$');

comment on column public.pixel_forge_students.supabase_auth_uid is
  'Supabase Auth user UUID for the new student authentication flow; null for unlinked legacy Firebase profiles.';
comment on column public.pixel_forge_students.legacy_firebase_uid is
  'Original Firebase UID retained for audit and safe legacy-account linking.';
comment on column public.pixel_forge_students.phone is
  'Verified E.164 phone number from Supabase Auth; nullable for email-only students.';

-- Separate rate-limit buckets for the new student profile bootstrap.
create table if not exists public.pixel_forge_student_auth_limits (
  scope text not null check (scope in ('ip','email','phone')),
  key_hash text not null check (char_length(key_hash) = 64),
  window_start timestamptz not null,
  attempts integer not null default 0 check (attempts >= 0),
  primary key (scope, key_hash, window_start)
);
alter table public.pixel_forge_student_auth_limits enable row level security;
revoke all on public.pixel_forge_student_auth_limits from public, anon, authenticated;
grant all on public.pixel_forge_student_auth_limits to service_role;

create or replace function public.pixel_forge_check_student_auth_limit(
  p_ip_hash text,
  p_identity_hash text,
  p_identity_scope text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_window timestamptz := date_trunc('hour', now());
  v_ip_count integer;
  v_identity_count integer;
begin
  if p_ip_hash is null or char_length(p_ip_hash) <> 64
     or p_identity_hash is null or char_length(p_identity_hash) <> 64
     or p_identity_scope not in ('email','phone') then
    raise exception 'Invalid student auth rate-limit key';
  end if;

  insert into public.pixel_forge_student_auth_limits(scope,key_hash,window_start,attempts)
  values ('ip',p_ip_hash,v_window,1)
  on conflict (scope,key_hash,window_start)
  do update set attempts = public.pixel_forge_student_auth_limits.attempts + 1
  returning attempts into v_ip_count;

  insert into public.pixel_forge_student_auth_limits(scope,key_hash,window_start,attempts)
  values (p_identity_scope,p_identity_hash,v_window,1)
  on conflict (scope,key_hash,window_start)
  do update set attempts = public.pixel_forge_student_auth_limits.attempts + 1
  returning attempts into v_identity_count;

  return jsonb_build_object(
    'allowed', v_ip_count <= 10 and v_identity_count <= 5,
    'ip_attempts', v_ip_count,
    'identity_attempts', v_identity_count
  );
end;
$$;

revoke all on function public.pixel_forge_check_student_auth_limit(text,text,text) from public, anon, authenticated;
grant execute on function public.pixel_forge_check_student_auth_limit(text,text,text) to service_role;

create or replace function public.pixel_forge_cleanup_student_auth_limits()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare v_deleted integer;
begin
  delete from public.pixel_forge_student_auth_limits
  where window_start < date_trunc('hour', now()) - interval '7 days';
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;
revoke all on function public.pixel_forge_cleanup_student_auth_limits() from public, anon, authenticated;
grant execute on function public.pixel_forge_cleanup_student_auth_limits() to service_role;

commit;

-- Verification queries (run after the migration):
-- select column_name, is_nullable, data_type from information_schema.columns
-- where table_schema='public' and table_name='pixel_forge_students'
--   and column_name in ('uid','email','phone','supabase_auth_uid','legacy_firebase_uid')
-- order by column_name;
-- select count(*) as unlinked_legacy_profiles
-- from public.pixel_forge_students where supabase_auth_uid is null;
-- select count(*) as auth_rate_limit_rows from public.pixel_forge_student_auth_limits;

-- Rollback notes:
-- Do not drop legacy uid, email, Firebase users, or existing student rows.
-- If rollback is required after rollout, first disable the new student auth UI and Edge Function.
-- Then remove only the new objects after confirming no active users depend on them:
-- drop function if exists public.pixel_forge_cleanup_student_auth_limits();
-- drop function if exists public.pixel_forge_check_student_auth_limit(text,text,text);
-- drop table if exists public.pixel_forge_student_auth_limits;
-- alter table public.pixel_forge_students drop constraint if exists pixel_forge_students_phone_e164_check;
-- alter table public.pixel_forge_students drop constraint if exists pixel_forge_students_supabase_auth_uid_fkey;
-- drop index if exists public.pixel_forge_students_phone_uidx;
-- drop index if exists public.pixel_forge_students_email_normalized_uidx;
-- drop index if exists public.pixel_forge_students_supabase_auth_uid_uidx;
-- alter table public.pixel_forge_students drop column if exists phone;
-- alter table public.pixel_forge_students drop column if exists supabase_auth_uid;
-- alter table public.pixel_forge_students drop column if exists legacy_firebase_uid;
-- Only restore email NOT NULL if no phone-only profiles remain; otherwise keep email nullable.
-- select count(*) from public.pixel_forge_students where email is null;
-- alter table public.pixel_forge_students alter column email set not null;
