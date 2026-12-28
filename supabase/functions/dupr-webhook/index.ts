// Kitchen Circuit "dupr-webhook": DUPR posts rating changes here (topics RATING and RATING_SEED).
// URL registered with DUPR: <functions>/dupr-webhook?k=<token derived from the client secret>. Requests without the token are ignored.
// Always answers 200 quickly (DUPR requires it for test and real messages).
import { createClient } from "npm:@supabase/supabase-js@2";

const ENV = (Deno.env.get("DUPR_ENV") ?? "uat").toLowerCase();
const SECRET = Deno.env.get("DUPR_CLIENT_SECRET") ?? "";
async function hookToken(): Promise<string> {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(`tkc-webhook:${SECRET}`));
  return Array.from(new Uint8Array(d)).map((b) => b.toString(16).padStart(2, "0")).join("").slice(0, 40);
}
const sb = createClient(Deno.env.get("SUPABASE_URL") ?? "", Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "");
const ok = () => new Response(JSON.stringify({ ok: true }), { status: 200, headers: { "Content-Type": "application/json" } });
const num = (v: unknown) => (v == null || v === "NR" || v === "" || isNaN(Number(v)) ? null : Number(v));

Deno.serve(async (req) => {
  if (req.method !== "POST") return ok();
  const k = new URL(req.url).searchParams.get("k") ?? "";
  let body: any = null;
  try { body = await req.json(); } catch { return ok(); }
  if (!SECRET || k !== (await hookToken())) return ok(); // not from our registration: ignore silently
  try {
    const event = String(body?.event ?? "");
    let msg = body?.message;
    if (typeof msg === "string") { try { msg = JSON.parse(msg); } catch { msg = null; } }
    const duprId = msg?.duprId ? String(msg.duprId) : null;
    await sb.from("dupr_webhook_log").insert({ event, dupr_id: duprId, payload: body });
    if (duprId && (event === "RATING" || event === "RATING_SEED")) {
      const doubles = num(msg?.rating?.doubles), singles = num(msg?.rating?.singles);
      const now = new Date().toISOString();
      const { data: links } = await sb.from("dupr_links").update({ doubles, singles, updated_at: now }).eq("dupr_id", duprId).select("player_id");
      // Only live (production) ratings may change TKC player profiles.
      if (ENV === "prod" && links?.length) {
        for (const l of links) await sb.from("players").update({ dupr_rating: doubles, dupr_singles: singles }).eq("id", l.player_id);
      }
    }
  } catch (_) { /* never fail the webhook */ }
  return ok();
});
