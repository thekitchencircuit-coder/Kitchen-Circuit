// Kitchen Circuit "dupr" Edge Function (DUPR Partner API, server side only).
// Secrets (Supabase > Edge Functions > Secrets, never in the website code):
//   DUPR_CLIENT_KEY, DUPR_CLIENT_SECRET, DUPR_ENV ("uat" or "prod", default "uat")
// Actions (POST JSON {action, ...}):
//   ping          - checks the keys by fetching a partner token (returns only ok/env)
//   clubRole      - organizer only: the organizer's DUPR club roles (from their connected DUPR account)
//   uploadMatches - organizer + club Director/Organizer: send up to 100 matches to DUPR, saved in dupr_matches
//   updateMatch   - organizer + club role: change a match's scores (or players) on DUPR
//   deleteMatch   - organizer + club role: remove a match from DUPR
//   listMatches   - organizer only: matches TKC has sent
//   connect       - a signed-in player sends the tokens from the DUPR login window; we verify them
//                   with DUPR, store them server-side and set the player's DUPR ID and ratings
//   loginUrl      - returns the DUPR login iframe URL (needs only the client key, never the secret)
//   registerWebhook - registers TKC's fixed rating webhook URL with DUPR (safe to repeat; takes no input)
//   subscribeAll    - subscribes every connected player to rating changes (takes no input)
//   eligibility     - a signed-in player: live check of their DUPR link, BASIC_L1 and DUPR+ (premium) status,
//                     and catches up their ratings from DUPR (in case a webhook was missed)
//   disconnect      - a signed-in player: unsubscribe from rating updates and remove their DUPR link
// DUPR user tokens are refreshed automatically (x-refresh-token) when DUPR says they've expired.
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

async function dupr(path: string, payload: unknown, method = "POST") {
  const res = await fetch(`${BASE}${path}`, {
    method,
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

const CLUB_ID = Number(Deno.env.get("DUPR_CLUB_ID") ?? (ENV === "prod" ? "0" : "5196420574"));

// The organizer's own DUPR club roles, read with their (read-only) DUPR user token from dupr_links.
async function clubRoles(playerId: string) {
  const sb = createClient(SUPABASE_URL, SERVICE_KEY);
  const { data: link } = await sb.from("dupr_links").select("player_id, access_token, refresh_token, dupr_id").eq("player_id", playerId).maybeSingle();
  if (!link) return { connected: false, roles: [] as { clubId: number; clubName: string; role: string }[] };
  const r = await userCall(link, "/user/club/membership");
  const raw = r.body?.results ?? r.body?.result ?? r.body ?? [];
  const list = (Array.isArray(raw) ? raw : (raw?.membership ?? raw?.clubs ?? raw?.memberships ?? [])) as any[];
  const roles = list.map((c) => ({ clubId: Number(c.clubId ?? c.id), clubName: String(c.clubName ?? c.name ?? ""), role: String(c.role ?? c.clubRole ?? "") }));
  return { connected: true, duprId: link.dupr_id, status: r.status, roles, shape: roles.length ? undefined : JSON.stringify(r.body).slice(0, 600) };
}
async function requireClubAdmin(playerId: string) {
  const c = await clubRoles(playerId);
  if (!c.connected) throw new Error("Connect your DUPR account first (the club director's account)");
  const mine = c.roles.find((x) => x.clubId === CLUB_ID);
  if (!mine || !["DIRECTOR", "ORGANIZER"].includes(mine.role.toUpperCase())) {
    throw new Error(`Your DUPR account isn't a Director or Organizer of club ${CLUB_ID}`);
  }
  return mine;
}

// DUPR tournament entitlements: BASIC_L1 is required for everything (missing = restricted/banned); PREMIUM_L1 = DUPR+.
function tiers(ent: any) {
  const t = new Set<string>();
  for (const s of ent?.subscriptions ?? []) {
    if (s?.status && String(s.status).toLowerCase() !== "active") continue;
    for (const x of s?.entitlements?.tournaments ?? []) t.add(String(x));
  }
  return { basic: t.has("BASIC_L1"), premium: t.has("BASIC_L1") && t.has("PREMIUM_L1") };
}
// Re-reads a player's entitlements from DUPR right now (falls back to the last saved copy if DUPR can't be reached).
async function liveEntitlements(link: any) {
  const r = await userCall(link, "/subscription/active", "POST").catch(() => null);
  if (r?.status === 200 && r.body) {
    const sb = createClient(SUPABASE_URL, SERVICE_KEY);
    await sb.from("dupr_links").update({ entitlements: r.body, entitlements_at: new Date().toISOString() }).eq("player_id", link.player_id);
    return r.body;
  }
  return link.entitlements;
}
// Every player in a match must be connected to TKC and have DUPR's BASIC_L1 entitlement (PREMIUM_L1 for DUPR+ events).
async function checkPlayers(ids: string[], premium = false) {
  const sb = createClient(SUPABASE_URL, SERVICE_KEY);
  const { data } = await sb.from("dupr_links").select("player_id, dupr_id, access_token, refresh_token, entitlements").in("dupr_id", ids);
  const byId = new Map((data ?? []).map((r: any) => [r.dupr_id, r]));
  const problems: string[] = [];
  for (const id of ids) {
    const r: any = byId.get(id);
    if (!r) { problems.push(`${id} hasn't connected DUPR to TKC`); continue; }
    const t = tiers(await liveEntitlements(r));
    if (!t.basic) problems.push(`${id} doesn't have DUPR basic eligibility (BASIC_L1)`);
    else if (premium && !t.premium) problems.push(`${id} doesn't have DUPR+ (this is a DUPR+ members only event)`);
  }
  return problems;
}

type InMatch = { identifier?: string; event: string; bracket?: string; date: string; format: "SINGLES" | "DOUBLES"; a: string[]; b: string[]; scoresA: number[]; scoresB: number[] };
function team(ids: string[], scores: number[]) {
  const t: Record<string, unknown> = { player1: ids[0], player2: ids[1] ?? null };
  scores.slice(0, 5).forEach((v, i) => { t[`game${i + 1}`] = Number(v); });
  return t;
}
function toDupr(m: InMatch, identifier: string) {
  return {
    identifier, event: m.event, bracket: m.bracket ?? "", matchDate: m.date, format: m.format,
    location: "Richmond, BC", matchType: "SIDEOUT", matchSource: "CLUB", clubId: CLUB_ID, matchPlayType: "TOURNAMENT",
    teamA: team(m.a, m.scoresA), teamB: team(m.b, m.scoresB),
  };
}
function validMatch(m: InMatch): string | null {
  const n = m.format === "SINGLES" ? 1 : 2;
  if (!m.event || !/^\d{4}-\d{2}-\d{2}$/.test(m.date ?? "")) return "Event name and date (yyyy-mm-dd) are required";
  if (m.a?.length !== n || m.b?.length !== n) return `${m.format} needs ${n} player(s) per team`;
  if (new Set([...m.a, ...m.b]).size !== n * 2) return "A player can't be on both teams";
  if (!m.scoresA?.length || m.scoresA.length !== m.scoresB?.length) return "Each game needs a score for both teams";
  return null;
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

// Same as asUser, but with a saved dupr_links row: if DUPR says the token expired, refresh it once (DUPR rotates the refresh token, so both are saved) and retry.
async function userCall(link: any, path: string, method = "GET") {
  let r = await asUser(link.access_token, path, method);
  if ((r.status === 401 || r.status === 403) && link.refresh_token) {
    const fresh = await refreshUserToken(link);
    if (fresh) r = await asUser(fresh, path, method);
    else if (link._fatal) {
      // Refresh token expired or consent revoked: the player has to log in with DUPR again.
      const sb = createClient(SUPABASE_URL, SERVICE_KEY);
      await sb.from("dupr_links").update({ needs_reconnect: true, updated_at: new Date().toISOString() }).eq("player_id", link.player_id);
      link.needs_reconnect = true;
    }
  }
  return r;
}
async function refreshUserToken(link: any): Promise<string | null> {
  const res = await fetch(`${PUBLIC}/auth/v2.0/refresh`, { headers: { "x-refresh-token": link.refresh_token } });
  const b: any = await res.json().catch(() => null);
  link._fatal = [400, 401, 403, 410].includes(res.status); // DUPR says the refresh token is expired or revoked
  const t = b?.result?.accessToken ?? b?.result?.token ?? b?.result ?? b?.accessToken ?? b?.token;
  if (!res.ok || typeof t !== "string" || !t) return null;
  const nr = b?.result?.refreshToken ?? b?.refreshToken ?? link.refresh_token;
  const sb = createClient(SUPABASE_URL, SERVICE_KEY);
  await sb.from("dupr_links").update({ access_token: t, refresh_token: nr, updated_at: new Date().toISOString() }).eq("player_id", link.player_id);
  link.access_token = t; link.refresh_token = nr;
  return t;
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
    needs_reconnect: false,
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
    if (input.action === "eligibility") {
      const me = await currentUser(req);
      if (!me) return reply({ error: "Sign in first" }, 401);
      const sb0 = createClient(SUPABASE_URL, SERVICE_KEY);
      const { data: link } = await sb0.from("dupr_links").select("player_id, dupr_id, access_token, refresh_token, entitlements, doubles, singles, needs_reconnect").eq("player_id", me.id).maybeSingle();
      if (!link) return reply({ connected: false, basic: false, premium: false });
      const ent = await liveEntitlements(link);
      // Catch up ratings from DUPR (covers any missed webhook).
      let doubles = link.doubles, singles = link.singles;
      if (!link.needs_reconnect) {
        const info = await userCall(link, "/public/user/info").catch(() => null);
        const u = info?.status === 200 ? (info.body?.results?.[0] ?? info.body?.result ?? null) : null;
        if (u) {
          const num = (v: unknown) => (v == null || v === "NR" || isNaN(Number(v)) ? null : Number(v));
          doubles = num(u?.ratings?.doubles ?? u?.stats?.doubles); singles = num(u?.ratings?.singles ?? u?.stats?.singles);
          await sb0.from("dupr_links").update({ doubles, singles }).eq("player_id", me.id);
          if (ENV === "prod") await sb0.from("players").update({ dupr_rating: doubles, dupr_singles: singles }).eq("id", me.id);
        }
      }
      return reply({ connected: true, duprId: link.dupr_id, doubles, singles, needsReconnect: link.needs_reconnect === true, ...tiers(ent) });
    }
    if (input.action === "disconnect") {
      const me = await currentUser(req);
      if (!me) return reply({ error: "Sign in first" }, 401);
      const sb0 = createClient(SUPABASE_URL, SERVICE_KEY);
      const { data: link } = await sb0.from("dupr_links").select("dupr_id").eq("player_id", me.id).maybeSingle();
      if (!link) return reply({ ok: true });
      await dupr("/user/v1.0/subscribe/webhook-event", { duprIds: [link.dupr_id], topic: "RATING" }, "DELETE").catch(() => null);
      await sb0.from("dupr_links").delete().eq("player_id", me.id);
      if (ENV === "prod") await sb0.from("players").update({ dupr_connected: false }).eq("id", me.id);
      return reply({ ok: true });
    }
    if (!(await isOrganizer(req))) return reply({ error: "Organizers only" }, 403);
    const me = await currentUser(req);
    if (!me) return reply({ error: "Sign in first" }, 401);
    const sb = createClient(SUPABASE_URL, SERVICE_KEY);
    switch (input.action) {
      case "clubRole":
        return reply({ clubId: CLUB_ID, ...(await clubRoles(me.id)) });
      case "listMatches": {
        const { data } = await sb.from("dupr_matches").select("*").eq("env", ENV).order("created_at", { ascending: false }).limit(200);
        return reply({ matches: data ?? [] });
      }
      case "uploadMatches": {
        const list = (Array.isArray(input.matches) ? input.matches : []) as InMatch[];
        if (!list.length || list.length > 100) return reply({ error: "Send 1 to 100 matches" }, 400);
        await requireClubAdmin(me.id);
        for (const m of list) { const bad = validMatch(m); if (bad) return reply({ error: bad }, 400); }
        let premium = input.premium === true;
        const eventId = input.eventId ? String(input.eventId) : null;
        if (eventId) {
          const { data: ev } = await sb.from("events").select("dupr_plus").eq("id", eventId).maybeSingle();
          if (!ev) return reply({ error: `Event ${eventId} not found` }, 400);
          premium = premium || ev.dupr_plus === true;
        }
        const problems = await checkPlayers([...new Set(list.flatMap((m) => [...m.a, ...m.b]))], premium);
        if (problems.length) return reply({ error: problems.join("; ") }, 400);
        const payload = list.map((m) => toDupr(m, m.identifier || `tkc-${ENV}-${crypto.randomUUID()}`));
        const r = await dupr("/match/v1.0/batch", payload);
        const results: any[] = r.body?.result?.matchCodes ?? r.body?.result?.successes ?? (Array.isArray(r.body?.result) ? r.body.result : []);
        const errors: any[] = r.body?.result?.errors ?? r.body?.errors ?? [];
        for (const p of payload) {
          const ok = results.find((x) => (x?.identifier ?? x?.result?.identifier) === p.identifier);
          const code = ok?.matchCode ?? ok?.result?.matchCode ?? null;
          const err = errors.find((x) => x?.identifier === p.identifier);
          const m = list[payload.indexOf(p)];
          await sb.from("dupr_matches").upsert({
            identifier: p.identifier, match_code: code, club_id: CLUB_ID, event: p.event, bracket: p.bracket, match_date: p.matchDate,
            format: p.format, team_a: { players: m.a, scores: m.scoresA }, team_b: { players: m.b, scores: m.scoresB },
            status: code ? "uploaded" : "error", last_error: code ? null : JSON.stringify(err ?? r.body).slice(0, 500),
            created_by: me.email, env: ENV, event_id: eventId, updated_at: new Date().toISOString(),
          });
        }
        return reply({ status: r.status, uploaded: results.length, errors, raw: results.length ? undefined : r.body });
      }
      case "updateMatch":
      case "deleteMatch": {
        const id = String(input.identifier ?? "");
        const { data: row } = await sb.from("dupr_matches").select("*").eq("identifier", id).maybeSingle();
        if (!row || !row.match_code) return reply({ error: "Match not found or not on DUPR" }, 404);
        await requireClubAdmin(me.id);
        if (input.action === "deleteMatch") {
          const r = await dupr("/match/v1.0/delete", { matchCode: row.match_code, identifier: id }, "DELETE");
          if (r.status === 200) await sb.from("dupr_matches").update({ status: "deleted", updated_at: new Date().toISOString() }).eq("identifier", id);
          return reply({ status: r.status, result: r.body?.status ?? null, detail: r.status === 200 ? undefined : r.body });
        }
        const m: InMatch = {
          event: String(input.event ?? row.event), bracket: String(input.bracket ?? row.bracket ?? ""), date: String(input.date ?? row.match_date),
          format: row.format, a: (input.a as string[]) ?? row.team_a.players, b: (input.b as string[]) ?? row.team_b.players,
          scoresA: (input.scoresA as number[]) ?? row.team_a.scores, scoresB: (input.scoresB as number[]) ?? row.team_b.scores,
        };
        const bad = validMatch(m); if (bad) return reply({ error: bad }, 400);
        if (input.a || input.b) {
          let prem = false;
          if (row.event_id) { const { data: ev } = await sb.from("events").select("dupr_plus").eq("id", row.event_id).maybeSingle(); prem = ev?.dupr_plus === true; }
          const problems = await checkPlayers([...new Set([...m.a, ...m.b])], prem);
          if (problems.length) return reply({ error: problems.join("; ") }, 400);
        }
        const r = await dupr("/match/v1.0/update", { ...toDupr(m, id), matchId: Number(row.match_code) });
        if (r.status === 200) {
          await sb.from("dupr_matches").update({ team_a: { players: m.a, scores: m.scoresA }, team_b: { players: m.b, scores: m.scoresB },
            event: m.event, bracket: m.bracket, match_date: m.date, status: "updated", last_error: null, updated_at: new Date().toISOString() }).eq("identifier", id);
        }
        return reply({ status: r.status, result: r.body?.status ?? null, detail: r.status === 200 ? undefined : r.body });
      }
      default:
        return reply({ error: "Unknown action" }, 400);
    }
  } catch (e) {
    return reply({ error: String((e as Error).message ?? e) }, 500);
  }
});
