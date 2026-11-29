import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const allowedOrigins = new Set([
  "https://pixelforge.jo3.org",
  "https://pixelforge-z2in.onrender.com",
  Deno.env.get("PIXELFORGE_ADMIN_ORIGIN") ?? "",
  "http://localhost:8000",
].filter(Boolean));

function cors(request: Request) {
  const origin = request.headers.get("Origin") ?? "";
  return {
    ...(allowedOrigins.has(origin) ? { "Access-Control-Allow-Origin": origin } : {}),
    "Access-Control-Allow-Headers": "authorization, apikey, content-type",
    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
    "Vary": "Origin",
  };
}
function json(body: unknown, status = 200, request?: Request) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...(request ? cors(request) : {}), "Content-Type": "application/json" },
  });
}
function required(name: string): string {
  const value = Deno.env.get(name);
  if (!value) throw new Error(`Missing server secret: ${name}`);
  return value;
}
function adminDb() {
  return createClient(required("SUPABASE_URL"), required("SUPABASE_SERVICE_ROLE_KEY"), {
    auth: { persistSession: false, autoRefreshToken: false },
  });
}
function normalizeEmail(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const email = value.trim().toLowerCase();
  return /^\S+@\S+\.\S+$/.test(email) ? email : null;
}
function normalizePhone(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const phone = value.trim();
  return /^\+[1-9][0-9]{7,14}$/.test(phone) ? phone : null;
}
async function sha256(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, "0")).join("");
}
async function verifyTurnstile(token: string, request: Request): Promise<boolean> {
  if (!token) return false;
  const body = new URLSearchParams({ secret: required("TURNSTILE_SECRET_KEY"), response: token });
  const ip = request.headers.get("cf-connecting-ip") ||
    request.headers.get("x-real-ip") ||
    request.headers.get("x-forwarded-for")?.split(",")[0]?.trim() || "";
  if (ip) body.set("remoteip", ip);
  const response = await fetch("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body,
  });
  if (!response.ok) return false;
  const result = await response.json();
  return result.success === true;
}
async function authenticate(request: Request) {
  const token = request.headers.get("Authorization")?.match(/^Bearer\s+(.+)$/i)?.[1];
  if (!token) return null;
  const verifier = createClient(required("SUPABASE_URL"), required("SUPABASE_ANON_KEY"), {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data, error } = await verifier.auth.getUser(token);
  if (error || !data.user) return null;
  return data.user;
}

Deno.serve(async request => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: cors(request) });
  const origin = request.headers.get("Origin") ?? "";
  // Dashboard/server-to-server requests may omit Origin. Enforce the allowlist whenever a browser Origin is supplied; bearer-token authentication remains mandatory below.
  if (origin && !allowedOrigins.has(origin)) return json({ error: "Origin is not allowed." }, 403, request);
  if (request.method !== "GET" && request.method !== "POST") return json({ error: "Method not allowed." }, 405, request);

  try {
    const user = await authenticate(request);
    if (!user) return json({ error: "A valid student authentication session is required." }, 401, request);

    const email = user.email_confirmed_at ? normalizeEmail(user.email) : null;
    const phone = user.phone_confirmed_at ? normalizePhone(user.phone) : null;
    if (!email && !phone) {
      return json({ error: "Verify your email address or phone number before continuing." }, 403, request);
    }

    const db = adminDb();
    const { data: linked, error: linkedError } = await db.from("pixel_forge_students")
      .select("uid,supabase_auth_uid,email,phone,full_name,status,created_at")
      .eq("supabase_auth_uid", user.id).limit(2);
    if (linkedError) throw linkedError;
    if ((linked ?? []).length > 1) return json({ error: "Student identity conflict. Contact the administrator." }, 409, request);
    if (linked?.[0]) {
      if (linked[0].status !== "active") return json({ error: "This student account is suspended. Contact the administrator." }, 403, request);
      return json({ student: linked[0] }, 200, request);
    }

    const { data: emailMatches, error: emailError } = email
      ? await db.from("pixel_forge_students").select("uid,supabase_auth_uid,email,phone,full_name,status,created_at").eq("email", email).limit(2)
      : { data: [], error: null };
    if (emailError) throw emailError;
    const { data: phoneMatches, error: phoneError } = phone
      ? await db.from("pixel_forge_students").select("uid,supabase_auth_uid,email,phone,full_name,status,created_at").eq("phone", phone).limit(2)
      : { data: [], error: null };
    if (phoneError) throw phoneError;

    const matches = new Map<string, any>();
    for (const profile of [...(emailMatches ?? []), ...(phoneMatches ?? [])]) matches.set(profile.uid, profile);
    if (matches.size > 1 || (emailMatches?.length ?? 0) > 1 || (phoneMatches?.length ?? 0) > 1) {
      return json({ error: "More than one existing student profile matches this identity. Contact the administrator for safe account linking." }, 409, request);
    }

    const body = request.method === "POST" ? await request.json() : {};
    if (typeof body.website === "string" && body.website.trim()) {
      return json({ error: "Student profile could not be created." }, 400, request);
    }
    const turnstileToken = typeof body.turnstile_token === "string" ? body.turnstile_token : "";
    if (!await verifyTurnstile(turnstileToken, request)) {
      return json({ error: "Complete the anti-bot verification and try again." }, 403, request);
    }

    const ip = request.headers.get("cf-connecting-ip") ||
      request.headers.get("x-real-ip") ||
      request.headers.get("x-forwarded-for")?.split(",")[0]?.trim() || "";
    if (!ip) return json({ error: "Signup protection is temporarily unavailable. Please try again." }, 503, request);
    const identity = email ?? phone!;
    const scope = email ? "email" : "phone";
    const secret = required("STUDENT_RATE_LIMIT_HASH_SECRET");
    const [ipHash, identityHash] = await Promise.all([
      sha256(secret + ":" + ip),
      sha256(secret + ":" + identity),
    ]);
    const { data: limit, error: limitError } = await db.rpc("pixel_forge_check_student_auth_limit", {
      p_ip_hash: ipHash,
      p_identity_hash: identityHash,
      p_identity_scope: scope,
    });
    if (limitError) throw limitError;
    if (!limit?.allowed) return json({ error: "Too many student profile attempts. Please try again later." }, 429, request);

    const existing = [...matches.values()][0];
    const metadata = user.user_metadata ?? {};
    const requestedName = typeof body.full_name === "string" ? body.full_name.trim() : "";
    const metadataName = typeof metadata.full_name === "string" ? metadata.full_name.trim()
      : typeof metadata.name === "string" ? metadata.name.trim() : "";
    const fullName = existing?.full_name || metadataName || requestedName;
    if (fullName.length < 2 || fullName.length > 120) {
      return json({ error: "Enter your full name (2–120 characters) to create your student profile." }, 400, request);
    }

    if (existing) {
      if (existing.status !== "active") return json({ error: "This student account is suspended. Contact the administrator." }, 403, request);
      if (existing.supabase_auth_uid && existing.supabase_auth_uid !== user.id) {
        return json({ error: "This student profile is already linked to another login. Contact the administrator." }, 409, request);
      }
      const { data: updated, error: updateError } = await db.from("pixel_forge_students")
        .update({
          supabase_auth_uid: user.id,
          phone: phone ?? existing.phone,
          updated_at: new Date().toISOString(),
        })
        .eq("uid", existing.uid)
        .is("supabase_auth_uid", null)
        .select("uid,supabase_auth_uid,email,phone,full_name,status,created_at")
        .single();
      if (updateError) {
        if (updateError.code === "PGRST116") return json({ error: "This student profile was linked by another request. Sign in again." }, 409, request);
        throw updateError;
      }
      return json({ student: updated, linked_legacy_profile: true }, 200, request);
    }

    const { data: created, error: createError } = await db.from("pixel_forge_students")
      .insert({
        uid: "supabase:" + user.id,
        supabase_auth_uid: user.id,
        email,
        phone,
        full_name: fullName,
      })
      .select("uid,supabase_auth_uid,email,phone,full_name,status,created_at")
      .single();
    if (createError) {
      if (createError.code === "23505") return json({ error: "An account already exists for this verified email or phone. Sign in using the linked method or contact the administrator." }, 409, request);
      throw createError;
    }
    return json({ student: created, linked_legacy_profile: false }, 201, request);
  } catch (error) {
    console.error("PixelForge student profile error:", error);
    return json({ error: "Student profile request failed. Check the student-profile Edge Function logs." }, 500, request);
  }
});
