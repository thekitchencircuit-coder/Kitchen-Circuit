// Kitchen Circuit "dupr" Edge Function (DUPR Partner API, server side only).
// Secrets (Supabase > Edge Functions > Secrets, never in the website code):
//   DUPR_CLIENT_KEY, DUPR_CLIENT_SECRET, DUPR_ENV ("uat" or "prod", default "uat")
// Actions (POST JSON {action, ...}):
//   ping          - checks the keys by fetching a partner token (returns only ok/env)
//   createMatches - uploads up to 100 matches in one call (organizer only)
//   connect       - a signed-in player sends the tokens from the DUPR login window; we verify them
//                   with DUPR, store them server-side and set the player's DUPR ID and ratings
//   loginUrl      - returns the DUPR login iframe URL (needs only the client key, never the secret)
//   registerWebhook - registers TKC's fixed rating webhook URL with DUPR (safe to repeat; takes no input)
//   subscribeAll    - subscribes every connected player to rating changes (takes no input)
import { createClient } from "npm:@supabase/supabase-js@2";

const ENV = (Deno.env.get("DUPR_ENV") ?? "uat").toLowerCase();
const BASE = ENV === "prod" ? "https://prod.mydupr.com/api" : "https://uat.mydupr.com/api";
const PUBLIC = ENV === "prod" ? "https://api.dupr.gg" : "https://api.uat.dupr.gg";
const KEY = Deno.env.get("DUPR_CLIENT_KEY") ?? "";
const SECRET = Deno.env.get("DUPR_CLIENT_SECRET") ?? "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") ?? "";
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
// Webhook token derived from the client secret, so no extra secret is needed and nobody has to type one.
async function hookToken(): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`tkc-webhook:${SECRET}`));
  return Array.from(new Uint8Array(d)).map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 40);
}

// Subscribe players to DUPR rating changes (DUPR then sends a RATING_SEED with the current rating).
async function subscribeRatings(duprIds: string[]) {
  if (!duprIds.length || !SECRET) return null;
  return await dupr("/user/v1.0/subscribe/webhook-event", { duprIds, topic: "RATING" });
}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
function reply(obj: unknown, status = 200) {
  return new Response(JSON.stringify(obj), { status, headers: { ...CORS, "Content-Type": "application/json" } });
}

// Partner token: valid 1 hour, cached in memory for 50 minutes.
let cached: { token: string; until: number } | null = null;
async function partnerToken(): Promise<string> {
  if (cached && Date.now() < cached.until) return cached.token;
  if (!KEY || !SECRET) throw new Error("DUPR keys are not set in Supabase secrets");
  const res = await fetch(`${BASE}/auth/v1.0/token`, {
    method: "POST",
    headers: { "x-authorization": btoa(`${KEY}:${SECRET}`), "Content-Type": "application/json" },
  });
  const body = await res.json().catch(() => ({}));
  const token = body?.result?.token ?? body?.token ?? body?.accessToken ?? body?.result?.accessToken;
  if (!res.ok || !token) throw new Error(`DUPR token request failed (${res.status})`);
  cached = { token, until: Date.now() + 50 * 60 * 1000 };
  return token;
}

async function dupr(path: string, payload: unknown) {
  const res = await fetch(`${BASE}${path}`, {
    method: "POST",
    headers: { Authorization: `Bearer ${await partnerToken()}`, "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
  return { status: res.status, body: await res.json().catch(() => null) };
}

// Only signed-in TKC organizers (the existing is_editor() check) may call this function.
async function isOrganizer(req: Request): Promise<boolean> {
  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return false;
  const sb = createClient(SUPABASE_URL, SERVICE_KEY, { global: { headers: { Authorization: auth } } });
  const { data, error } = await sb.rpc("is_editor");
  return !error && data === true;
}

// The signed-in player (Supabase auth user) making this call.
async function currentUser(req: Request): Promise<{ id: string; email: string } | null> {
  const auth = req.headers.get("Authorization") ?? "";
  if (!auth.startsWith("Bearer ")) return null;
  const sb = createClient(SUPABASE_URL, SERVICE_KEY);
  const { data } = await sb.auth.getUser(auth.slice(7));
  return data?.user?.id ? { id: data.user.id, email: data.user.email ?? "" } : null;
}

// Calls DUPR's player-side API with the player's own (read-only) token.
async function asUser(token: string, path: string, method = "GET") {
  const res = await fetch(`${PUBLIC}${path}`, { method, headers: { Authorization: `Bearer ${token}` } });
  return { status: res.status, body: await res.json().catch(() => null) };
}

async function connect(me: { id: string; email: string }, userToken: string, refreshToken: string) {
  const playerId = me.id;
  const info = await asUser(userToken, "/public/user/info");
  const u = info.body?.results?.[0] ?? info.body?.result ?? null;
  const duprId = u?.duprId ?? u?.dupr_id ?? null;
  if (info.status !== 200 || !duprId) throw new Error(`Could not verify the DUPR login (${info.status}${info.body ? ", fields: " + Object.keys(info.body).join("/") : ""})`);
  const ent = await asUser(userToken, "/subscription/active", "POST");
  const num = (v: unknown) => (v == null || v === "NR" || isNaN(Number(v)) ? null : Number(v));
  const doubles = num(u?.ratings?.doubles ?? u?.stats?.doubles);
  const singles = num(u?.ratings?.singles ?? u?.stats?.singles);
  const sb = createClient(SUPABASE_URL, SERVICE_KEY);
  // Make sure the player has a TKC profile row (first-time sign-ins may not have saved one yet).
  const { data: existing } = await sb.from("players").select("id").eq("id", playerId).maybeSingle();
  if (!existing) await sb.from("players").insert({ id: playerId, email: me.email, name: u?.fullName ?? "" });
  const { error } = await sb.from("dupr_links").upsert({
    player_id: playerId, dupr_id: String(duprId), dupr_user_id: u?.id ?? null,
    access_token: userToken, refresh_token: refreshToken, doubles, singles,
    entitlements: ent.body ?? null, entitlements_at: new Date().toISOString(), updated_at: new Date().toISOString(),
  });
  if (error) throw new Error(error.message.includes("dupr_links_dupr_id") ? "That DUPR account is already connected to another player" : "Could not save the DUPR link");
  await subscribeRatings([String(duprId)]).catch(() => null);
  // Only the live (production) DUPR link may change a player's TKC profile; test (UAT) IDs stay in dupr_links.
  if (ENV === "prod") {
    await sb.from("players").update({ dupr_id: String(duprId), dupr_rating: doubles, dupr_singles: singles, dupr_connected: true }).eq("id", playerId);
  }
  return { duprId: String(duprId), doubles, singles };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return reply({ ok: true });
  if (req.method !== "POST") return reply({ error: "POST only" }, 405);
  let input: Record<string, unknown> = {};
  try { input = await req.json(); } catch { return reply({ error: "Bad JSON" }, 400); }
  try {
    if (input.action === "ping") {
      await partnerToken();
      return reply({ ok: true, env: ENV });
    }
    if (input.action === "loginUrl") {
      const host = ENV === "prod" ? "https://dashboard.dupr.com" : "https://uat.dupr.gg";
      return reply({ url: `${host}/login-external-app/${btoa(KEY)}` });
    }
    if (input.action === "registerWebhook" || input.action === "subscribeAll") {
      if (input.action === "registerWebhook") {
        const r = await dupr("/v1.0/webhook", { webhookUrl: `${SUPABASE_URL}/functions/v1/dupr-webhook?k=${await hookToken()}`, topics: ["RATING"] });
        return reply({ status: r.status, result: r.body?.status ?? r.body?.message ?? null, detail: r.status === 200 ? undefined : r.body });
      }
      const sb = createClient(SUPABASE_URL, SERVICE_KEY);
      const { data } = await sb.from("dupr_links").select("dupr_id");
      const r = await subscribeRatings((data ?? []).map((x: { dupr_id: string }) => x.dupr_id));
      return reply({ status: r?.status ?? null, result: r?.body?.status ?? r?.body?.message ?? null, detail: r?.status === 200 ? undefined : r?.body });
    }
    if (input.action === "connect") {
      const me = await currentUser(req);
      if (!me) return reply({ error: "Sign in first" }, 401);
      const t = String(input.userToken ?? ""), r = String(input.refreshToken ?? "");
      if (!t || !r) return reply({ error: "Missing DUPR tokens" }, 400);
      return reply({ ok: true, ...(await connect(me, t, r)) });
    }
    if (!(await isOrganizer(req))) return reply({ error: "Organizers only" }, 403);
    switch (input.action) {
      case "createMatches": {
        const matches = Array.isArray(input.matches) ? input.matches : [];
        if (!matches.length || matches.length > 100) return reply({ error: "Send 1 to 100 matches" }, 400);
        return reply(await dupr("/match/v1.0/batch", matches));
      }
      default:
        return reply({ error: "Unknown action" }, 400);
    }
  } catch (e) {
    return reply({ error: String((e as Error).message ?? e) }, 500);
  }
});
