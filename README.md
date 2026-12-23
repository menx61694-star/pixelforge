# PixelForge

Official website for **PixelForge** (`pixelforge.jo3.org`), built as a static frontend hosted on GitHub Pages backed by Supabase (PostgreSQL, Storage, Edge Functions) and Firebase (Auth, Firestore, Storage rules).

## Architecture

### Frontend (Static HTML/CSS/JS)
- **Public site:** `index.html`, `script.js`, `styles.css`, `seo.js`, `layout.js`, `maintenance-mode.js`, `nav-tools.js`, `nav-responsive.js`
- **Document Library:** `library.html`, `library.js`, `library.css`, plus category pages (`books-resources.html`, `exam-materials.html`, `other-documents.html`, `pdf-documents.html`, `study-notes.html`, `technology-guides.html`). Uses a canvas-based PDF.js viewer (`#pdf-preview-renderer`) with SRI integrity verification so clickable PDF link annotations are disabled.
- **PYQ Practice Hub:** `pyq.html`, `pyq.js`, `pyq.css` — exam-wise previous year question papers with bookmarks, recently viewed history, and the canvas-based PDF.js preview viewer.
- **Online Mock Tests:** `mock-tests.html`, `mock-tests.js`, `mock-tests.css`, `mock-test-exam.html`, `mock-test-exam.js`, `mock-test-exam.css`
- **Student Auth:** `login.html`, `signup.html`, `dashboard.html`, `student-auth.js`, `student.css`
- **Tools:** `tools.html`, `tools.js`
- **Admin Panel:** `admin.html`, `admin.js`, `admin.css`

### Backend (Supabase)
- **Edge Functions (`supabase/functions/`):**
  - `analytics` — privacy-first analytics and summary reporting
  - `google-drive-files` — Drive listing, upload, rename, delete, publish/unpublish, and `public-download`
  - `google-drive-oauth` — multi-account Google Drive OAuth flow
  - `mock-test-management` — admin test CRUD, JSON bulk import, and public timed exam attempts
  - `site-settings` — audited site settings, announcements, SEO, homepage layout, contact inbox, feedback
  - `student-profile` — Supabase Auth student profile lifecycle (see `docs/PHASE-28-STUDENT-AUTH-SETUP.md`)
  - `user-management` — role-based admin/editor/viewer accounts and Firebase ID token verification
- **Database migrations:** `supabase/phase-*.sql`, `supabase/dual-storage-publishing.sql`, `supabase/google-drive-*.sql`
- **Storage policies:** `supabase-public-storage-policies.sql`, `supabase-storage-policies.sql`

### Firebase Rules
- `firebase.json`, `firestore.rules`, `storage.rules` — locked to the owner admin UID with default-deny on all other collections/paths.

## Local Verification

Run JavaScript syntax checks and the full contract/regression test suite (requires Node.js 20+):

```bash
for file in *.js; do node --check "$file"; done
node --test tests/*.test.js
```

To type-check Supabase Edge Functions (requires Deno 2.x):

```bash
for fn in supabase/functions/*/index.ts; do deno check "$fn"; done
```

## CI & Deployment
- **`.github/workflows/google-drive-oauth-check.yml`** — runs syntax checks on all root `.js` files, executes all `tests/*.test.js`, and runs `deno check` on all Edge Functions.
- **`.github/workflows/student-auth-foundation-check.yml`** — checks `student-profile` and whitespace on PRs and pushes to `main`.
- **`.github/workflows/deploy-phase-2-functions.yml`** — deploys core Edge Functions to Supabase and runs unauthenticated/preflight smoke tests.
- **GitHub Pages** — deploys static site assets from `main` to `pixelforge.jo3.org`.
