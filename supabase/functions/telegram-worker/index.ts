import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const allowedOrigins = new Set([
  "https://pixelforge.jo3.org",
  ...(Deno.env.get("PIXELFORGE_ADMIN_ORIGIN") ? [Deno.env.get("PIXELFORGE_ADMIN_ORIGIN")!] : []),
  "http://localhost:8000",
]);

const FIREBASE_PROJECT_ID = "pixelforge-66f0c";
const MAX_FILE_SIZE_BYTES = 2 * 1024 * 1024 * 1024; // 2 GiB baseline
const PAIRING_TTL_MS = 5 * 60 * 1000; // 5 minutes
const LEASE_TTL_MS = 10 * 60 * 1000; // 10 minutes
const DEFAULT_STAGING_BUCKET = "telegram-staging";
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const SHA256_RE = /^[0-9a-f]{64}$/;
const ERROR_CODE_RE = /^[a-z0-9_]{1,64}$/;
const TOKEN_MIN_LEN = 32;
const TOKEN_MAX_LEN = 256;

interface WorkerIdentity {
  device_id: string;
  owner_uid: string;
  scopes: string[];
  app_version: string | null;
}

function corsHeaders(request: Request): Record<string, string> {
  const origin = request.headers.get("Origin") ?? "";
  return {
    ...(allowedOrigins.has(origin) ? { "Access-Control-Allow-Origin": origin } : {}),
    "Access-Control-Allow-Headers": "authorization, apikey, content-type",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Vary": "Origin",
  };
}

function json(body: unknown, status = 200, request?: Request): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...(request ? corsHeaders(request) : {}),
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}

function required(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Missing server secret: ${name}`);
  return value;
}

function supabaseAdmin() {
  return createClient(required("SUPABASE_URL"), required("SUPABASE_SERVICE_ROLE_KEY"), {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const buffer = new ArrayBuffer(bytes.byteLength);
  new Uint8Array(buffer).set(bytes);
  return buffer;
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

function generateOpaqueToken(byteLength = 32): string {
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

async function sha256Hex(value: string): Promise<string> {
  const encoded = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", toArrayBuffer(encoded));
  return bytesToHex(new Uint8Array(digest));
}

async function sha256BytesHex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", toArrayBuffer(bytes));
  return bytesToHex(new Uint8Array(digest));
}

function sanitizeErrorMessage(value: unknown): string {
  const raw = typeof value === "string" ? value : "";
  return raw.replace(/[\x00-\x1f\x7f]/g, " ").trim().slice(0, 500);
}

function bearerToken(request: Request): string | null {
  const header = request.headers.get("Authorization") ?? "";
  const match = header.match(/^Bearer\s+(.+)$/i);
  if (!match) return null;
  const token = match[1].trim();
  if (token.length < TOKEN_MIN_LEN || token.length > TOKEN_MAX_LEN) return null;
  return token;
}

async function verifyFirebaseUser(request: Request): Promise<string | null> {
  const authorization = request.headers.get("Authorization") ?? "";
  const match = authorization.match(/^Bearer\s+(.+)$/i);
  if (!match) return null;
  const idToken = match[1].trim();
  const response = await fetch(
    `https://identitytoolkit.googleapis.com/v1/accounts:lookup?key=${encodeURIComponent(required("FIREBASE_WEB_API_KEY"))}`,
    {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ idToken }),
    },
  );
  if (!response.ok) return null;
  const payload = await response.json();
  const account = payload.users?.[0];
  if (!account || account.disabled === true) return null;
  const tokenPayload = idToken.split(".")[1];
  if (!tokenPayload) return null;
  const normalized = tokenPayload.replace(/-/g, "+").replace(/_/g, "/");
  const claims = JSON.parse(atob(normalized + "=".repeat((4 - normalized.length % 4) % 4)));
  if (
    claims.iss !== `https://securetoken.google.com/${FIREBASE_PROJECT_ID}` ||
    claims.aud !== FIREBASE_PROJECT_ID ||
    claims.sub !== account.localId
  ) {
    return null;
  }
  return account.localId as string;
}

async function hasTelegramPermission(uid: string, permission: string): Promise<boolean> {
  const db = supabaseAdmin();
  const { data: userRow, error: userError } = await db
    .from("pixel_forge_users")
    .select("role,status")
    .eq("uid", uid)
    .maybeSingle();
  if (userError || !userRow || userRow.status !== "active") return false;
  const { data: permRow, error: permError } = await db
    .from("pixel_forge_role_permissions")
    .select("allowed")
    .eq("role", userRow.role)
    .eq("permission", permission)
    .maybeSingle();
  if (permError) return false;
  return permRow?.allowed === true;
}

async function authenticateWorker(request: Request, requiredScope: string): Promise<WorkerIdentity | null> {
  const token = bearerToken(request);
  if (!token) return null;
  const tokenHash = await sha256Hex(token);
  const db = supabaseAdmin();
  const { data, error } = await db
    .schema("private")
    .rpc("telegram_authenticate_worker", { p_token_hash: tokenHash });
  if (error || !Array.isArray(data) || data.length === 0) return null;
  const worker = data[0] as WorkerIdentity;
  if (!Array.isArray(worker.scopes) || !worker.scopes.includes(requiredScope)) return null;
  return worker;
}

async function readJson(request: Request): Promise<Record<string, unknown> | null> {
  try {
    const parsed = await request.json();
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
    return parsed as Record<string, unknown>;
  } catch {
    return null;
  }
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders(request) });

  // Browser requests must match the allowlist. Android worker / server requests may omit Origin,
  // and remain protected by bearer-token authentication on every route.
  const origin = request.headers.get("Origin") ?? "";
  if (origin && !allowedOrigins.has(origin)) {
    return json({ error: "Origin is not allowed." }, 403, request);
  }

  const url = new URL(request.url);
  const action = url.searchParams.get("action") ?? "";

  try {
    const db = supabaseAdmin();
    const privateDb = db.schema("private");

    // ------------------------------------------------------------------
    // Worker pairing (consumes a single-use short-lived challenge)
    // ------------------------------------------------------------------
    if (request.method === "POST" && action === "pair") {
      const body = await readJson(request);
      if (!body) return json({ error: "Invalid JSON body." }, 400, request);
      const challenge = typeof body.challenge === "string" ? body.challenge.trim() : "";
      const deviceLabel = typeof body.device_label === "string" ? body.device_label.trim() : "";
      const appVersion = typeof body.app_version === "string" ? body.app_version.trim().slice(0, 40) : "";
      if (challenge.length < TOKEN_MIN_LEN || challenge.length > TOKEN_MAX_LEN) {
        return json({ error: "Invalid pairing challenge." }, 400, request);
      }
      if (deviceLabel.length < 1 || deviceLabel.length > 80) {
        return json({ error: "Device label must be 1–80 characters." }, 400, request);
      }

      const challengeHash = await sha256Hex(challenge);
      const workerToken = generateOpaqueToken(32);
      const tokenHash = await sha256Hex(workerToken);

      const { data, error } = await privateDb.rpc("telegram_consume_pairing_challenge", {
        p_challenge_hash: challengeHash,
        p_device_label: deviceLabel,
        p_token_hash: tokenHash,
        p_app_version: appVersion,
      });
      if (error || !Array.isArray(data) || data.length === 0) {
        return json({ error: "Pairing challenge is invalid, expired, or already used." }, 401, request);
      }
      const row = data[0] as { device_id: string; scopes: string[] };
      // Returned exactly once; only token_hash is stored server-side.
      return json({
        device_id: row.device_id,
        worker_token: workerToken,
        scopes: row.scopes,
      }, 201, request);
    }

    // ------------------------------------------------------------------
    // Worker-token-authenticated operations (Android mediator)
    // ------------------------------------------------------------------
    if (request.method === "POST" && action === "heartbeat") {
      const worker = await authenticateWorker(request, "heartbeat");
      if (!worker) return json({ error: "Invalid worker credentials." }, 401, request);
      const body = (await readJson(request)) ?? {};
      const appVersion = typeof body.app_version === "string" ? body.app_version.trim().slice(0, 40) : "";
      const { data, error } = await privateDb.rpc("telegram_device_heartbeat", {
        p_device_id: worker.device_id,
        p_app_version: appVersion,
      });
      if (error) throw error;
      if (data !== true) return json({ error: "Worker is unavailable." }, 401, request);
      return json({ ok: true, server_time: new Date().toISOString() }, 200, request);
    }

    if (request.method === "POST" && action === "claim") {
      const worker = await authenticateWorker(request, "jobs:claim");
      if (!worker) return json({ error: "Invalid worker credentials." }, 401, request);
      const leaseToken = generateOpaqueToken(32);
      const leaseTokenHash = await sha256Hex(leaseToken);
      const leaseExpiresAt = new Date(Date.now() + LEASE_TTL_MS).toISOString();

      const { data, error } = await privateDb.rpc("telegram_claim_job", {
        p_device_id: worker.device_id,
        p_lease_token_hash: leaseTokenHash,
        p_lease_expires_at: leaseExpiresAt,
      });
      if (error) throw error;
      if (!Array.isArray(data) || data.length === 0) {
        return json({ job: null }, 200, request);
      }
      const claimed = data[0] as {
        job_id: string;
        operation: string;
        document_id: string | null;
        staging_object_path: string;
        expected_size: number | null;
        expected_sha256: string | null;
        attempt_count: number;
        lease_expires_at: string;
      };
      return json({
        job: {
          job_id: claimed.job_id,
          operation: claimed.operation,
          document_id: claimed.document_id,
          staging_object_path: claimed.staging_object_path,
          expected_size: claimed.expected_size,
          expected_sha256: claimed.expected_sha256,
          attempt_count: claimed.attempt_count,
          lease_expires_at: claimed.lease_expires_at,
          lease_token: leaseToken,
        },
      }, 200, request);
    }

    if (request.method === "POST" && action === "job-start") {
      const worker = await authenticateWorker(request, "jobs:update");
      if (!worker) return json({ error: "Invalid worker credentials." }, 401, request);
      const body = await readJson(request);
      const jobId = typeof body?.job_id === "string" ? body.job_id.trim() : "";
      const leaseToken = typeof body?.lease_token === "string" ? body.lease_token.trim() : "";
      if (!UUID_RE.test(jobId) || leaseToken.length < TOKEN_MIN_LEN || leaseToken.length > TOKEN_MAX_LEN) {
        return json({ error: "Valid job_id and lease_token are required." }, 400, request);
      }
      const { data, error } = await privateDb.rpc("telegram_job_start", {
        p_job_id: jobId,
        p_device_id: worker.device_id,
        p_lease_token_hash: await sha256Hex(leaseToken),
      });
      if (error) throw error;
      if (data !== true) return json({ error: "Lease is invalid, expired, or job cannot start." }, 409, request);
      return json({ ok: true, status: "running" }, 200, request);
    }

    if (request.method === "POST" && action === "job-progress") {
      const worker = await authenticateWorker(request, "jobs:update");
      if (!worker) return json({ error: "Invalid worker credentials." }, 401, request);
      const body = await readJson(request);
      const jobId = typeof body?.job_id === "string" ? body.job_id.trim() : "";
      const leaseToken = typeof body?.lease_token === "string" ? body.lease_token.trim() : "";
      const progressBytes = Number(body?.progress_bytes);
      if (
        !UUID_RE.test(jobId) ||
        leaseToken.length < TOKEN_MIN_LEN || leaseToken.length > TOKEN_MAX_LEN ||
        !Number.isInteger(progressBytes) || progressBytes < 0 || progressBytes > MAX_FILE_SIZE_BYTES
      ) {
        return json({ error: "Valid job_id, lease_token, and progress_bytes are required." }, 400, request);
      }
      const leaseExpiresAt = new Date(Date.now() + LEASE_TTL_MS).toISOString();
      const { data, error } = await privateDb.rpc("telegram_job_progress", {
        p_job_id: jobId,
        p_device_id: worker.device_id,
        p_lease_token_hash: await sha256Hex(leaseToken),
        p_progress_bytes: progressBytes,
        p_lease_expires_at: leaseExpiresAt,
      });
      if (error) throw error;
      if (data !== true) {
        return json({ error: "Progress update rejected (stale lease, backwards progress, or throttled)." }, 409, request);
      }
      return json({ ok: true, lease_expires_at: leaseExpiresAt }, 200, request);
    }

    if (request.method === "POST" && action === "job-complete") {
      const worker = await authenticateWorker(request, "jobs:update");
      if (!worker) return json({ error: "Invalid worker credentials." }, 401, request);
      const body = await readJson(request);
      const jobId = typeof body?.job_id === "string" ? body.job_id.trim() : "";
      const leaseToken = typeof body?.lease_token === "string" ? body.lease_token.trim() : "";
      const reportedSize = Number(body?.actual_size);
      const reportedSha256 = typeof body?.actual_sha256 === "string" ? body.actual_sha256.trim().toLowerCase() : "";
      const messageRef = typeof body?.telegram_message_reference === "string"
        ? body.telegram_message_reference.trim()
        : "";
      if (
        !UUID_RE.test(jobId) ||
        leaseToken.length < TOKEN_MIN_LEN || leaseToken.length > TOKEN_MAX_LEN ||
        !Number.isInteger(reportedSize) || reportedSize < 0 || reportedSize > MAX_FILE_SIZE_BYTES ||
        !SHA256_RE.test(reportedSha256) ||
        messageRef.length > 200
      ) {
        return json({ error: "Invalid job completion payload." }, 400, request);
      }

      const leaseTokenHash = await sha256Hex(leaseToken);
      const { data: jobRow, error: jobLookupError } = await db
        .from("pixel_forge_telegram_storage_jobs")
        .select("operation,staging_object_path")
        .eq("id", jobId)
        .eq("owner_uid", worker.owner_uid)
        .eq("device_id", worker.device_id)
        .eq("lease_token_hash", leaseTokenHash)
        .eq("status", "running")
        .maybeSingle();
      if (jobLookupError) throw jobLookupError;
      if (!jobRow) return json({ error: "Lease is invalid, expired, or job is not running." }, 409, request);

      // Independently inspect the exact staging object before marking a job succeeded.
      const stagingBucket = Deno.env.get("TELEGRAM_STAGING_BUCKET") || DEFAULT_STAGING_BUCKET;
      const { data: stagedBlob, error: stagedError } = await db.storage
        .from(stagingBucket)
        .download(jobRow.staging_object_path);
      if (stagedError || !stagedBlob) {
        return json({ error: "Staged object could not be verified." }, 409, request);
      }
      const stagedBytes = new Uint8Array(await stagedBlob.arrayBuffer());
      const verifiedSize = stagedBytes.byteLength;
      const verifiedSha256 = await sha256BytesHex(stagedBytes);
      if (verifiedSize !== reportedSize || verifiedSha256 !== reportedSha256) {
        return json({ error: "Staged object integrity check failed." }, 409, request);
      }

      const { data, error } = await privateDb.rpc("telegram_job_complete", {
        p_job_id: jobId,
        p_device_id: worker.device_id,
        p_lease_token_hash: leaseTokenHash,
        p_actual_size: verifiedSize,
        p_actual_sha256: verifiedSha256,
        p_telegram_message_reference: messageRef,
      });
      if (error) throw error;
      if (data !== true) return json({ error: "Completion rejected by server integrity checks." }, 409, request);
      return json({ ok: true, status: "succeeded" }, 200, request);
    }

    if (request.method === "POST" && action === "job-fail") {
      const worker = await authenticateWorker(request, "jobs:update");
      if (!worker) return json({ error: "Invalid worker credentials." }, 401, request);
      const body = await readJson(request);
      const jobId = typeof body?.job_id === "string" ? body.job_id.trim() : "";
      const leaseToken = typeof body?.lease_token === "string" ? body.lease_token.trim() : "";
      const rawCode = typeof body?.error_code === "string" ? body.error_code.trim() : "";
      const errorCode = ERROR_CODE_RE.test(rawCode) ? rawCode : "worker_error";
      const sanitizedError = sanitizeErrorMessage(body?.error_message);
      if (!UUID_RE.test(jobId) || leaseToken.length < TOKEN_MIN_LEN || leaseToken.length > TOKEN_MAX_LEN) {
        return json({ error: "Valid job_id and lease_token are required." }, 400, request);
      }
      const { data, error } = await privateDb.rpc("telegram_job_fail", {
        p_job_id: jobId,
        p_device_id: worker.device_id,
        p_lease_token_hash: await sha256Hex(leaseToken),
        p_error_code: errorCode,
        p_sanitized_error: sanitizedError,
      });
      if (error) throw error;
      if (data !== true) return json({ error: "Lease is invalid, expired, or job is not running." }, 409, request);
      return json({ ok: true }, 200, request);
    }

    // ------------------------------------------------------------------
    // Admin / browser operations (Firebase Auth + telegram.* permission)
    // ------------------------------------------------------------------
    const uid = await verifyFirebaseUser(request);
    if (!uid) return json({ error: "Firebase authentication required." }, 401, request);

    if (request.method === "POST" && action === "pairing-challenge") {
      if (!(await hasTelegramPermission(uid, "telegram.manage"))) {
        return json({ error: "Your role cannot manage Telegram worker devices." }, 403, request);
      }
      const challenge = generateOpaqueToken(32);
      const challengeHash = await sha256Hex(challenge);
      const expiresAt = new Date(Date.now() + PAIRING_TTL_MS).toISOString();
      const { error } = await privateDb.rpc("telegram_create_pairing_challenge", {
        p_owner_uid: uid,
        p_challenge_hash: challengeHash,
        p_expires_at: expiresAt,
      });
      if (error) throw error;
      // Returned once for pairing in the Android app; only challenge_hash is stored.
      return json({ challenge, expires_at: expiresAt }, 201, request);
    }

    if (request.method === "GET" && action === "devices") {
      if (!(await hasTelegramPermission(uid, "telegram.read"))) {
        return json({ error: "Your role cannot view Telegram worker devices." }, 403, request);
      }
      const { data, error } = await db
        .from("pixel_forge_telegram_worker_devices")
        .select("id,label,scopes,status,app_version,created_at,last_seen_at,revoked_at")
        .eq("owner_uid", uid)
        .order("created_at", { ascending: false });
      if (error) throw error;
      return json({ devices: data ?? [] }, 200, request);
    }

    if (request.method === "POST" && action === "revoke-device") {
      if (!(await hasTelegramPermission(uid, "telegram.manage"))) {
        return json({ error: "Your role cannot revoke Telegram worker devices." }, 403, request);
      }
      const body = await readJson(request);
      const deviceId = typeof body?.device_id === "string" ? body.device_id.trim() : "";
      if (!UUID_RE.test(deviceId)) return json({ error: "Valid device_id is required." }, 400, request);
      const { data, error } = await privateDb.rpc("telegram_revoke_device", {
        p_owner_uid: uid,
        p_device_id: deviceId,
      });
      if (error) throw error;
      if (data !== true) return json({ error: "Active device not found." }, 404, request);
      return json({ revoked: true, device_id: deviceId }, 200, request);
    }

    if (request.method === "POST" && action === "create-job") {
      if (!(await hasTelegramPermission(uid, "telegram.write"))) {
        return json({ error: "Your role cannot create Telegram storage jobs." }, 403, request);
      }
      const body = await readJson(request);
      if (!body) return json({ error: "Invalid JSON body." }, 400, request);
      const operation = typeof body.operation === "string" ? body.operation.trim() : "";
      const idempotencyKey = typeof body.idempotency_key === "string" ? body.idempotency_key.trim() : "";
      const documentId = body.document_id == null ? null : (typeof body.document_id === "string" ? body.document_id.trim() : "");
      const expectedSize = body.expected_size == null ? null : Number(body.expected_size);
      const expectedSha256 = body.expected_sha256 == null ? null : (typeof body.expected_sha256 === "string" ? body.expected_sha256.trim().toLowerCase() : "");

      if (operation !== "upload" && operation !== "download") {
        return json({ error: "Operation must be upload or download." }, 400, request);
      }
      if (idempotencyKey.length < 16 || idempotencyKey.length > 128) {
        return json({ error: "idempotency_key must be 16–128 characters." }, 400, request);
      }
      if (documentId !== null && !UUID_RE.test(documentId)) {
        return json({ error: "document_id must be a valid UUID." }, 400, request);
      }
      if (expectedSize !== null && (!Number.isInteger(expectedSize) || expectedSize < 0 || expectedSize > MAX_FILE_SIZE_BYTES)) {
        return json({ error: "expected_size must be between 0 and 2 GiB." }, 400, request);
      }
      if (expectedSha256 !== null && !SHA256_RE.test(expectedSha256)) {
        return json({ error: "expected_sha256 must be a 64-char lowercase hex string." }, 400, request);
      }

      // Server always generates the random staging path; caller-supplied paths are ignored.
      const stagingObjectPath = `${encodeURIComponent(uid)}/${crypto.randomUUID()}/${generateOpaqueToken(16)}`;
      const { data, error } = await privateDb.rpc("telegram_create_job", {
        p_owner_uid: uid,
        p_operation: operation,
        p_idempotency_key: idempotencyKey,
        p_staging_object_path: stagingObjectPath,
        p_document_id: documentId,
        p_expected_size: expectedSize,
        p_expected_sha256: expectedSha256,
      });
      if (error) return json({ error: "Could not create Telegram job." }, 400, request);
      const row = Array.isArray(data) ? data[0] as { job_id: string; job_status: string; was_created: boolean } : null;
      if (!row) return json({ error: "Could not create Telegram job." }, 500, request);
      return json({
        job_id: row.job_id,
        status: row.job_status,
        was_created: row.was_created,
      }, row.was_created ? 201 : 200, request);
    }

    if (request.method === "GET" && action === "jobs") {
      if (!(await hasTelegramPermission(uid, "telegram.read"))) {
        return json({ error: "Your role cannot view Telegram jobs." }, 403, request);
      }
      const { data, error } = await db
        .from("pixel_forge_telegram_storage_jobs")
        .select("id,operation,document_id,device_id,status,attempt_count,max_attempts,progress_bytes,expected_size,actual_size,error_code,sanitized_error,created_at,updated_at,completed_at")
        .eq("owner_uid", uid)
        .order("created_at", { ascending: false })
        .limit(100);
      if (error) throw error;
      return json({ jobs: data ?? [] }, 200, request);
    }

    if (request.method === "POST" && action === "cancel-job") {
      if (!(await hasTelegramPermission(uid, "telegram.delete"))) {
        return json({ error: "Your role cannot cancel Telegram jobs." }, 403, request);
      }
      const body = await readJson(request);
      const jobId = typeof body?.job_id === "string" ? body.job_id.trim() : "";
      if (!UUID_RE.test(jobId)) return json({ error: "Valid job_id is required." }, 400, request);
      const { data, error } = await privateDb.rpc("telegram_cancel_job", {
        p_owner_uid: uid,
        p_job_id: jobId,
      });
      if (error) throw error;
      if (data !== true) return json({ error: "Cancellable job not found." }, 404, request);
      return json({ cancelled: true, job_id: jobId }, 200, request);
    }

    return json({ error: "Unknown Telegram worker action." }, 404, request);
  } catch (error) {
    console.error("telegram-worker error:", error instanceof Error ? error.name : "unknown");
    return json({ error: "Telegram worker request failed." }, 500, request);
  }
});
