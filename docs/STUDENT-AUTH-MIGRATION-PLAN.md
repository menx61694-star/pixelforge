# Student Authentication Migration Plan

## Scope

Replace only the public Student Portal authentication with Supabase Auth:
- Email OTP (numeric one-time code; no password or magic-link-only flow).
- Phone OTP (SMS one-time code).
- Google OAuth (direct sign-in).
- All successful methods resolve to the same `pixel_forge_students` profile and `dashboard.html`.

Keep the Admin Portal on Firebase Authentication and keep `pixel_forge_users` as the separate admin/editor/viewer registry.

## Audited current state

- `login.html`, `signup.html`, `dashboard.html`, and `student-auth.js` currently load Firebase Auth compat 10.12.5.
- Student identities are currently stored in `pixel_forge_students.uid` as Firebase UIDs.
- `supabase/functions/user-management/index.ts` validates Firebase ID tokens for student registration/session and separately handles admin roles.
- Student signup currently has Cloudflare Turnstile preflight, disposable-email blocking, IP/email rate limiting, and a honeypot.
- Student table RLS denies browser access; service role access is used by the Edge Function.
- Admin authentication and role checks are independent and must not be changed by this migration.

## Target architecture

- Browser uses Supabase Auth JS for Email OTP, Phone OTP, and Google OAuth.
- Supabase Auth owns the student session and verified identity.
- A dedicated student-profile Edge Function validates the Supabase access token using Supabase Auth server-side and performs profile operations with the service role.
- `pixel_forge_students` gains a Supabase Auth UUID reference while retaining the existing Firebase UID as a nullable legacy identifier during migration.
- The student profile remains private to the Edge Function; no service-role key or provider secret is exposed to the browser.
- Google OAuth callback returns to the Student Portal only.
- Email OTP delivery uses Supabase Auth SMTP configured with a verified Resend sender/domain. Phone OTP uses a supported SMS provider configured in Supabase Auth.

## Safe legacy-account linking

- Do not auto-link accounts based only on an unverified email or phone value.
- Existing Firebase student profiles are linked only after the user proves control of the matching verified email through the new Supabase Auth flow and a server-side migration/link operation confirms the exact normalized email match.
- Ambiguous duplicate matches, suspended records, and conflicting identities must fail closed and require administrator review.
- Preserve legacy Firebase UID and profile history; do not delete Firebase users or existing rows as part of rollout.
- New phone-only students may have no email; profile schema and admin listing must handle nullable email without weakening existing admin identity rules.

## Implementation phases

### Phase 1 — Existing-state audit
- [x] Inspect student login, signup, dashboard, shared auth script and stylesheet.
- [x] Inspect student profile schema and signup rate-limit SQL.
- [x] Inspect user-management Edge Function and verify admin/student identity separation.
- [x] Confirm migration must preserve legacy Firebase UID and admin Firebase auth.
- [x] Record required provider configuration and migration safeguards.

### Phase 2 — Database and server foundation
- [x] Add additive migration for Supabase Auth UUID, nullable email/phone, normalized identity constraints and safe legacy linkage.
- [x] Create dedicated student-profile Edge Function; do not overload admin role authorization.
- [x] Preserve Turnstile and server-side IP/identity rate limits for public profile creation; honeypot input is supported.
- [x] Add server-side token ownership, suspended-account and duplicate-identity checks.
- [x] Add SQL verification/rollback notes; do not execute SQL automatically.

### Phase 3 — Student UI and client auth
- [ ] Add Email OTP request + six-digit code verification.
- [ ] Add Phone OTP request + six-digit SMS verification.
- [ ] Add Google OAuth direct login.
- [ ] Remove password and forgot-password controls only after all three new flows are wired.
- [ ] Keep shared dashboard and logout behavior.

### Phase 4 — Provider configuration and rollout
- [ ] Configure Supabase Auth SMTP with Resend (verified sender/domain and secret).
- [ ] Configure Supabase Phone Auth SMS provider and credentials.
- [ ] Enable Google OAuth provider and configure OAuth client/redirect URLs.
- [ ] Configure allowed redirect URLs for production and approved local development.
- [ ] Deploy Edge Function and apply reviewed SQL migration.

### Phase 5 — Verification and regression
- [ ] Test email OTP send, wrong code, expired code, replay, and successful verification.
- [ ] Test phone OTP send, wrong code, expired code, replay, and successful verification.
- [ ] Test Google OAuth success, cancel, and callback handling.
- [ ] Test legacy Firebase student linking and duplicate/conflicting identity rejection.
- [ ] Test suspended student rejection and admin student-management visibility.
- [ ] Confirm Admin Firebase login, roles, permissions and Google Drive flows are unchanged.
- [ ] Run static checks and inspect deployment logs before declaring complete.

## External configuration required

These values must be configured by the project owner in Supabase/Firebase/Google/Resend dashboards; never commit them:
- Supabase project URL and publishable key (public client config only).
- Resend SMTP credentials and verified sender identity.
- SMS provider credentials and sender/service configuration.
- Google OAuth client ID/secret and approved redirect URIs.
- Supabase Auth site URL and redirect allow-list.

## Phase 2 execution status

The Phase 2 code and documentation artifacts are authored on the feature branch and the Deno Edge Function type-check has passed in GitHub Actions. The SQL migration has **not** been applied and the Edge Function has **not** been deployed. Phase 2 remains operationally pending until the owner applies the reviewed SQL, deploys the function when the full client is ready, and verifies the database/function checks in the setup guide. No production Student Portal pages have been switched.

## Rollout rule

Do not switch production Student Portal pages to the new provider until Phase 2–5 are implemented and verified. Admin Firebase authentication remains untouched throughout.
