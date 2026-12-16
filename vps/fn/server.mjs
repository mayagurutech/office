// Office OS server functions on the VPS. Replaces the Supabase edge function `office-login`
// and the Apps Script `generateAINote`. nginx forwards /functions/v1/* here.
//
//   POST /functions/v1/office-login   { name, pin }  -> { user, token_hash }
//   POST /functions/v1/ai-note        { notes }      -> { note }   (needs a staff session)
//
// Talks to Auth and PostgREST through nginx's internal listener (SUPABASE_URL) with the
// service-role key, which never leaves the server.

import http from "node:http";
import { createClient } from "@supabase/supabase-js";

const PORT = Number(process.env.PORT || 3503);
const SITE_URL = process.env.SITE_URL || "";
const admin = createClient(process.env.SUPABASE_URL, process.env.SERVICE_ROLE_KEY, {
  auth: { persistSession: false, autoRefreshToken: false },
});

// ------------------------------------------------------------------ office-login
const MAX_FAILURES = 10;          // wrong PINs allowed per name...
const LOCKOUT_MINUTES = 15;       // ...within this window

async function officeLogin(body) {
  const name = String(body?.name ?? "").trim();
  const pin = String(body?.pin ?? "");
  if (!name || !pin || name.length > 100 || pin.length > 32) {
    return [401, { error: "Invalid Name or PIN." }];
  }

  const nameKey = name.toLowerCase();
  const since = new Date(Date.now() - LOCKOUT_MINUTES * 60_000).toISOString();

  const { count: failures, error: countErr } = await admin.from("login_attempts")
    .select("id", { count: "exact", head: true })
    .eq("name_key", nameKey)
    .gte("attempted_at", since);
  if (countErr) { console.error("login_attempts count:", countErr); return [500, { error: "Login service error." }]; }
  if ((failures ?? 0) >= MAX_FAILURES) {
    return [429, { error: `Too many wrong PINs. Try again in ${LOCKOUT_MINUTES} minutes.` }];
  }

  // Same match the app always used: case-insensitive exact name + exact PIN, exactly one row.
  const escapedName = name.replace(/[\\%_]/g, (c) => "\\" + c);
  const { data: users, error: userErr } = await admin.from("users")
    .select("*")
    .ilike("name", escapedName)
    .eq("pin", pin)
    .limit(2);
  if (userErr) { console.error("users lookup:", userErr); return [500, { error: "Login service error." }]; }

  if (!users || users.length !== 1) {
    await admin.from("login_attempts").insert({ name_key: nameKey });
    return [401, { error: "Invalid Name or PIN." }];
  }
  const user = users[0];
  await admin.from("login_attempts").delete().eq("name_key", nameKey);

  // One Auth user per Office OS user, keyed by the stable users.id (not the name).
  const email = `${user.id}@staff.officeos.local`;
  const { error: createErr } = await admin.auth.admin.createUser({
    email,
    email_confirm: true,
    app_metadata: { app_user_id: user.id },
  });
  if (createErr && createErr.code !== "email_exists") {
    console.error("createUser failed:", createErr);
    return [500, { error: "Login service error." }];
  }

  const { data: link, error: linkErr } = await admin.auth.admin.generateLink({ type: "magiclink", email });
  if (linkErr || !link?.properties?.hashed_token) {
    console.error("generateLink failed:", linkErr);
    return [500, { error: "Login service error." }];
  }
  if (link.user?.app_metadata?.app_user_id !== user.id) {
    await admin.auth.admin.updateUserById(link.user.id, {
      app_metadata: { ...link.user.app_metadata, app_user_id: user.id },
    });
  }

  return [200, { user, token_hash: link.properties.hashed_token }];
}

// ------------------------------------------------------------------ ai-note
const AI_NOTE_MAX_CHARS = 2000;
const AI_NOTE_LIMIT_PER_HOUR = 30;
const aiUsage = new Map(); // "staffId:hour" -> count

// The token is verified by getUser() first; only then is its payload read for the 2FA level.
function tokenClaims(token) {
  try { return JSON.parse(Buffer.from(token.split(".")[1], "base64url").toString("utf8")); } catch { return {}; }
}

async function requireStaff(authHeader) {
  const token = String(authHeader || "").replace(/^Bearer\s+/i, "").trim();
  if (!token) throw [401, "Please log in again to use this feature."];
  const { data, error } = await admin.auth.getUser(token);
  if (error || !data?.user) throw [401, "Your session has expired. Please log in again."];
  const staffId = data.user.app_metadata?.app_user_id;
  if (!staffId) throw [403, "Only Office OS staff can use this feature."];
  if (tokenClaims(token).aal !== "aal2") throw [403, "Please complete the authenticator code step first."];
  return String(staffId);
}

// ------------------------------------------------------------------ reset-2fa
// An admin removes another staff member's authenticator (lost / new phone). That person then
// sets up a new one at their next login. Admins cannot reset their own here.
async function reset2fa(body, authHeader) {
  let callerId;
  try { callerId = await requireStaff(authHeader); } catch ([status, msg]) { return [status, { error: msg }]; }

  const { data: caller, error: callerErr } = await admin.from("users").select("id, role, name").eq("id", callerId).single();
  if (callerErr || !caller || caller.role !== "Admin") return [403, { error: "Only admins can reset 2FA." }];

  const targetId = String(body?.user_id ?? "").trim();
  if (!/^[0-9a-zA-Z-]{1,64}$/.test(targetId)) return [400, { error: "Invalid user." }];
  if (targetId === String(callerId)) return [400, { error: "You cannot reset your own 2FA here." }];

  const { data: target, error: targetErr } = await admin.from("users").select("id, name").eq("id", targetId).single();
  if (targetErr || !target) return [404, { error: "User not found." }];

  const email = `${target.id}@staff.officeos.local`;
  const { data: list, error: listErr } = await admin.auth.admin.listUsers({ page: 1, perPage: 1000 });
  if (listErr) { console.error("listUsers:", listErr); return [500, { error: "Server error." }]; }
  const authUser = (list?.users || []).find((u) => u.email === email);
  if (!authUser) return [200, { ok: true, removed: 0 }]; // never logged in: nothing to reset

  const { data: factors, error: fErr } = await admin.auth.admin.mfa.listFactors({ userId: authUser.id });
  if (fErr) { console.error("listFactors:", fErr); return [500, { error: "Server error." }]; }
  let removed = 0;
  for (const f of factors?.factors || []) {
    const { error: dErr } = await admin.auth.admin.mfa.deleteFactor({ id: f.id, userId: authUser.id });
    if (dErr) { console.error("deleteFactor:", dErr); return [500, { error: "Server error." }]; }
    removed++;
  }
  console.log(`2FA reset for user ${target.id} by admin ${caller.id} (${removed} factor(s))`);
  return [200, { ok: true, removed }];
}

async function aiNote(body, authHeader) {
  let staffId;
  try { staffId = await requireStaff(authHeader); } catch ([status, msg]) { return [status, { error: msg }]; }

  const notes = String(body?.notes ?? "").trim();
  if (!notes) return [400, { error: "Please type some rough notes first." }];
  if (notes.length > AI_NOTE_MAX_CHARS) {
    return [400, { error: `Notes are too long for AI drafting (max ${AI_NOTE_MAX_CHARS} characters).` }];
  }

  // Per-staff hourly limit so a stolen session cannot run up the OpenRouter bill.
  const hour = Math.floor(Date.now() / 3_600_000);
  const key = `${staffId}:${hour}`;
  const used = aiUsage.get(key) || 0;
  if (used >= AI_NOTE_LIMIT_PER_HOUR) {
    return [429, { error: "AI drafting limit reached for this hour. Please try again later." }];
  }
  aiUsage.set(key, used + 1);
  for (const k of aiUsage.keys()) if (!k.endsWith(`:${hour}`)) aiUsage.delete(k);

  // The OpenRouter key lives in app_settings, hidden from staff by RLS.
  const { data: rows, error: keyErr } = await admin.from("app_settings")
    .select("setting_value").eq("setting_key", "office_os_gemini_key").limit(1);
  const apiKey = (!keyErr && rows?.[0]?.setting_value || "").trim();
  if (!apiKey) {
    return [500, { error: "AI drafting is not configured: add an OpenRouter key as office_os_gemini_key in app_settings." }];
  }

  const prompt = "Rewrite these rough debtor follow-up notes into a brief, professional summary for a firm's internal log. Do not use greetings or pleasantries. Keep it to 1-2 concise sentences. Rough notes: " + notes;
  try {
    const res = await fetch("https://openrouter.ai/api/v1/chat/completions", {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: "Bearer " + apiKey },
      body: JSON.stringify({
        model: "google/gemini-2.5-flash",
        messages: [{ role: "user", content: prompt }],
        max_tokens: 150,
      }),
      signal: AbortSignal.timeout(30_000),
    });
    const json = await res.json();
    const text = json?.choices?.[0]?.message?.content;
    if (!text) throw new Error(json?.error?.message || `HTTP ${res.status}`);
    return [200, { note: text.trim() }];
  } catch (e) {
    console.error("OpenRouter:", e);
    return [502, { error: "Failed to generate AI note (OpenRouter): " + e.message }];
  }
}

// ------------------------------------------------------------------ server
const routes = {
  "/functions/v1/office-login": (body) => officeLogin(body),
  "/functions/v1/ai-note": (body, req) => aiNote(body, req.headers.authorization),
  "/functions/v1/reset-2fa": (body, req) => reset2fa(body, req.headers.authorization),
};

function send(res, status, body) {
  res.writeHead(status, {
    "Content-Type": "application/json",
    "Access-Control-Allow-Origin": SITE_URL,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Cache-Control": "no-store",
  });
  res.end(body === undefined ? "" : JSON.stringify(body));
}

http.createServer(async (req, res) => {
  const path = (req.url || "").split("?")[0];
  const handler = routes[path];
  if (!handler) return send(res, 404, { error: "Not found" });
  if (req.method === "OPTIONS") return send(res, 204);
  if (req.method !== "POST") return send(res, 405, { error: "Method not allowed" });

  let raw = "";
  for await (const chunk of req) {
    raw += chunk;
    if (raw.length > 20_000) return send(res, 413, { error: "Request too large" });
  }
  let body;
  try { body = JSON.parse(raw || "{}"); } catch { return send(res, 400, { error: "Invalid request" }); }

  try {
    const [status, out] = await handler(body, req);
    send(res, status, out);
  } catch (e) {
    console.error(path, e);
    send(res, 500, { error: "Server error." });
  }
}).listen(PORT, "127.0.0.1", () => console.log(`officeos-fn listening on 127.0.0.1:${PORT}`));
