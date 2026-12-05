const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const root = path.resolve(__dirname, "..");
const read = (file) => fs.readFileSync(path.join(root, file), "utf8");
const migration = read("supabase/telegram-worker-foundation.sql");
const driveFunction = read("supabase/functions/google-drive-files/index.ts");
const dualStorage = read("supabase/dual-storage-publishing.sql");

test("Telegram foundation creates only provider-scoped worker tables", () => {
  assert.match(migration, /create table if not exists public\.pixel_forge_telegram_worker_devices/);
  assert.match(migration, /create table if not exists public\.pixel_forge_telegram_pairing_challenges/);
  assert.match(migration, /create table if not exists public\.pixel_forge_telegram_storage_jobs/);
  assert.doesNotMatch(migration, /alter table public\.pixel_forge_published_documents/i);
  assert.doesNotMatch(migration, /drop table|truncate table|delete from/i);
});

test("Raw pairing, worker and lease secrets are never represented as database columns", () => {
  assert.match(migration, /challenge_hash text not null/);
  assert.match(migration, /token_hash text not null unique/);
  assert.match(migration, /lease_token_hash text/);
  assert.doesNotMatch(migration, /\b(raw_token|worker_token|challenge_value|lease_token|api_hash|string_session|otp|two_factor_password)\s+text\b/i);
});

test("Browser roles receive no direct table privileges and RLS is enabled", () => {
  for (const table of [
    "pixel_forge_telegram_worker_devices",
    "pixel_forge_telegram_pairing_challenges",
    "pixel_forge_telegram_storage_jobs",
  ]) {
    assert.match(migration, new RegExp("alter table public\\." + table + " enable row level security", "i"));
    assert.match(migration, new RegExp("revoke all on table public\\." + table + " from anon, authenticated, public", "i"));
    assert.match(migration, new RegExp("grant all on table public\\." + table + " to service_role", "i"));
  }
});

test("Pairing challenges are hashed, expiring and single-use capable", () => {
  assert.match(migration, /challenge_hash text not null unique/);
  assert.match(migration, /expires_at timestamptz not null/);
  assert.match(migration, /consumed_at timestamptz/);
  assert.match(migration, /where consumed_at is null/);
});

test("Worker credentials are owner-scoped, revocable and hash-only", () => {
  assert.match(migration, /owner_uid text not null/);
  assert.match(migration, /token_hash text not null unique/);
  assert.match(migration, /status in \('active','revoked'\)/);
  assert.match(migration, /revoked_at timestamptz/);
});

test("Job records enforce Telegram-only operations, idempotency and bounded resource limits", () => {
  assert.match(migration, /provider text not null default 'telegram' check \(provider = 'telegram'\)/);
  assert.match(migration, /operation in \('upload','download'\)/);
  assert.match(migration, /unique index if not exists pixel_forge_telegram_jobs_idempotency_unique/);
  assert.match(migration, /attempt_count between 0 and 5/);
  assert.match(migration, /expected_size is null or expected_size between 0 and 2147483648/);
  assert.match(migration, /actual_size is null or actual_size between 0 and 2147483648/);
  assert.match(migration, /actual_sha256 text/);
});

test("Leased jobs require a device and lease; non-leased states must clear lease secrets", () => {
  assert.match(migration, /status in \('leased','running'\) and device_id is not null/);
  assert.match(migration, /lease_token_hash is not null and lease_expires_at is not null/);
  assert.match(migration, /status not in \('leased','running'\)[\s\S]*?lease_token_hash is null and lease_expires_at is null/);
});

test("Telegram migration leaves existing Google Drive SQL and gateway source untouched", () => {
  assert.match(dualStorage, /source in \('google_drive','supabase'\)/);
  assert.match(driveFunction, /action === "public-list"/);
  assert.match(driveFunction, /action === "public-download"/);
  assert.doesNotMatch(migration, /google_drive|drive_file_id|drive\.read|drive\.write|drive\.delete/i);
});
