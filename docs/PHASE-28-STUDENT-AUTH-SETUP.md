# Phase 28 — Student Auth Foundation Setup

This phase adds the database and server foundation only. It does **not** switch the live Student Portal to Supabase Auth.

## Before applying SQL

1. Confirm the Supabase project is the same project used by the current PixelForge Edge Functions.
2. Run this preflight query in Supabase SQL Editor:
   ```sql
   select lower(trim(email)) as normalized_email, count(*) as profiles
   from public.pixel_forge_students
   where email is not null and trim(email) <> ''
   group by lower(trim(email))
   having count(*) > 1;
   ```
3. If the query returns rows, resolve duplicate student records manually before continuing. Do not delete or merge profiles automatically.
4. Take a database backup/export of `public.pixel_forge_students`.

## Apply migration

Review and manually run `supabase/phase-28-student-auth-migration.sql` in Supabase SQL Editor.

The migration is transactional. It:
- Keeps the existing `uid` primary key and legacy Firebase UID.
- Adds nullable `supabase_auth_uid`, `phone`, and `legacy_firebase_uid`.
- Allows `email` to be null for phone-only students.
- Normalizes existing email values and enforces case-insensitive email uniqueness.
- Adds unique Supabase Auth UID and phone indexes.
- Adds service-role-only profile bootstrap rate-limit storage and RPCs.
- Does not create, delete, or migrate any Firebase Auth user.

If the migration stops with a duplicate-email error, resolve the duplicates and rerun the entire transaction. No partial changes should remain after a transactional failure.

## Deploy the profile Edge Function

Ensure these Edge Function secrets are configured:
- `TURNSTILE_SECRET_KEY`
- `STUDENT_RATE_LIMIT_HASH_SECRET`

Supabase provides the project URL, anon key and service-role key to Edge Functions through its standard environment. Do not add any service-role key to browser code or commit secrets.

Deploy from the repository root:
```sh
supabase functions deploy student-profile
```

The function requires a Supabase Auth access token (`verify_jwt = true`) and independently resolves the authenticated user. It checks verified email/phone claims, links only one exact verified legacy identity, rejects ambiguous/suspended/conflicting profiles, and creates new phone-only or email-backed profiles after Turnstile and rate-limit checks.

## Verify after applying/deploying

Run the verification queries at the bottom of the SQL migration. Also check:
- `student-profile` appears in Supabase Edge Functions.
- Function logs show no missing secret or database/RPC errors.
- Existing rows retain their original `uid` and `legacy_firebase_uid`.
- Browser roles still cannot select from or write to `pixel_forge_students`.

Do not enable the new student login UI until Phases 3–5 and provider configuration are complete.

## Rollback

Disable the new student-auth UI and function first. Preserve all existing student records and Firebase accounts. Follow the rollback comments in the SQL migration. If any phone-only profiles have been created, do not restore `email NOT NULL` until those records have been safely handled.
