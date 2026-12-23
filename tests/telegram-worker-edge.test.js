const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const root = path.resolve(__dirname, "..");
const read = (file) => fs.readFileSync(path.join(root, file), "utf8");

test("telegram-worker Edge Function is isolated and uses private-schema RPCs", () => {
  const fn = read("supabase/functions/telegram-worker/index.ts");
  const config = read("supabase/config.toml");
  assert.match(config, /\[functions\.telegram-worker\]\s+verify_jwt = false/);

  const requiredRpcs = [
    "telegram_create_pairing_challenge",
    "telegram_consume_pairing_challenge",
    "telegram_authenticate_worker",
    "telegram_device_heartbeat",
    "telegram_create_job",
    "telegram_claim_job",
    "telegram_job_start",
    "telegram_job_progress",
    "telegram_job_complete",
    "telegram_job_fail",
    "telegram_revoke_device",
    "telegram_cancel_job",
  ];
  for (const rpc of requiredRpcs) {
    assert.ok(fn.includes(`"${rpc}"`), `telegram-worker must call private RPC ${rpc}`);
  }
  assert.match(fn, /db\.schema\("private"\)/);
});

test("telegram-worker preserves CORS allowlist, safe projections, and secret redaction", () => {
  const fn = read("supabase/functions/telegram-worker/index.ts");
  assert.match(fn, /"https:\/\/pixelforge\.jo3\.org"/);
  assert.match(fn, /PIXELFORGE_ADMIN_ORIGIN/);
  assert.match(fn, /if \(origin && !allowedOrigins\.has\(origin\)\)/);
  assert.match(fn, /"Cache-Control": "no-store"/);
  assert.doesNotMatch(fn, /select\([^)]*token_hash/);
  assert.doesNotMatch(fn, /select\([^)]*lease_token_hash/);
  assert.doesNotMatch(fn, /console\.(log|info|warn|error)\([^)]*(Authorization|workerToken|leaseToken|challenge)/i);
});

test("telegram-worker verifies staged object integrity before completing jobs", () => {
  const fn = read("supabase/functions/telegram-worker/index.ts");
  assert.match(fn, /db\.storage\s*\.from\(stagingBucket\)\s*\.download\(jobRow\.staging_object_path\)/);
  assert.match(fn, /sha256BytesHex\(stagedBytes\)/);
  assert.match(fn, /verifiedSize !== reportedSize \|\| verifiedSha256 !== reportedSha256/);
  assert.match(fn, /p_actual_size: verifiedSize/);
  assert.match(fn, /p_actual_sha256: verifiedSha256/);
});

test("telegram permissions migration adds only telegram.* keys with approved role defaults", () => {
  const sql = read("supabase/migrations/20261223000100_telegram_permissions.sql");
  for (const key of ["telegram.read", "telegram.write", "telegram.delete", "telegram.manage"]) {
    assert.ok(sql.includes(`'${key}'`), `Missing permission key ${key}`);
  }
  assert.match(sql, /\('admin',\s*'telegram\.manage',\s*true\)/);
  assert.match(sql, /\('editor',\s*'telegram\.write',\s*true\)/);
  assert.match(sql, /\('editor',\s*'telegram\.delete',\s*false\)/);
  assert.match(sql, /\('editor',\s*'telegram\.manage',\s*false\)/);
  assert.match(sql, /\('viewer',\s*'telegram\.read',\s*true\)/);
  assert.match(sql, /\('viewer',\s*'telegram\.write',\s*false\)/);
  assert.match(sql, /on conflict \(role, permission\) do nothing/i);
  assert.doesNotMatch(sql, /drive\.|vault\./);
});

test("Android WorkerApiClient enforces HTTPS and supervisor shuts down heartbeat cleanly", () => {
  const client = read("android-worker-spike/app/src/main/java/com/pixelforge/telegramworkerspike/WorkerApiClient.kt");
  const service = read("android-worker-spike/app/src/main/java/com/pixelforge/telegramworkerspike/TelegramSupervisorService.kt");
  assert.match(client, /startsWith\("https:\/\/"\)/);
  assert.match(client, /CONNECT_TIMEOUT_MS = 30_000/);
  assert.match(client, /READ_TIMEOUT_MS = 120_000/);
  assert.doesNotMatch(client, /service_role|SUPABASE_SERVICE_ROLE_KEY/i);
  assert.match(service, /HEARTBEAT_INTERVAL_SECONDS = 60L/);
  assert.match(service, /stopHeartbeatLoop\(\)/);
  assert.match(service, /onTimeout\(startId: Int, fgsType: Int\)/);
  assert.match(service, /FOREGROUND_SERVICE_IMMEDIATE/);
});
