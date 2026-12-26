// Timecode: everything about paid plans. Needs the secrets STRIPE_SECRET_KEY and RESEND_API_KEY. Deploy with JWT verification off.
//  - Stripe events: never trusted. Only the id is read, and the subscription is looked up at Stripe with our own key.
//  - The app (signed in): checkout, switch, cancel, resume, billing.
//  - {action:"mail"}, every hour from the database: sends plan emails that are due. Safe for anyone to call, each goes out once.
// Prices are found by lookup key (timecode_basic_year, timecode_pro_year), so test and live need no code change.
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { "Content-Type": "application/json", ...CORS } });
const LIVE = "https://timecodelog.com/", TEST = "https://julianclassen02.github.io/timecode-test/";
const PLAN: Record<string, { name: string; year: string; has: string }> = {
  timecode_basic_year: { name: "Basic", year: "£19", has: "10 sessions a month" },
  timecode_pro_year: { name: "Pro", year: "£39", has: "25 sessions a month, sharing and groups, and 5 paper log scans a month" },
};
const keyOf = (plan: string) => `timecode_${plan}_year`, planOf = (key: string) => (/^timecode_(basic|pro)_year$/.exec(key || "") || [])[1];
const env = (k: string) => Deno.env.get(k) || "";
// deno-lint-ignore no-explicit-any
type Any = any;

const db = (path: string, o: RequestInit = {}) =>
  fetch(`${env("SUPABASE_URL")}/rest/v1/${path}`, { ...o, headers: { apikey: env("SUPABASE_SERVICE_ROLE_KEY"), Authorization: "Bearer " + env("SUPABASE_SERVICE_ROLE_KEY"), "Content-Type": "application/json", ...(o.headers || {}) } });
const rpc = async (fn: string, body: unknown) => { const r = await db("rpc/" + fn, { method: "POST", body: JSON.stringify(body) }); if (!r.ok) throw new Error(fn); return await r.json(); };
class StripeError extends Error { constructor(public status: number, public code: string) { super("stripe"); } }
async function stripe(path: string, form?: Record<string, string>, method = form ? "POST" : "GET", idem?: string): Promise<Any> {
  const r = await fetch("https://api.stripe.com/v1/" + path, {
    method, headers: { Authorization: "Bearer " + env("STRIPE_SECRET_KEY"), "Stripe-Version": "2026-09-30.endive", ...(form ? { "Content-Type": "application/x-www-form-urlencoded" } : {}), ...(idem ? { "Idempotency-Key": idem } : {}) },
    ...(form ? { body: new URLSearchParams(form).toString() } : {}),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) { console.error("stripe", method, path.split("?")[0], r.status, j?.error?.code || j?.error?.type, String(j?.error?.message || "").slice(0, 200)); throw new StripeError(r.status, j?.error?.code || ""); }
  return j;
}
const priceId = async (plan: string) => (await stripe(`prices?active=true&limit=1&lookup_keys[]=${keyOf(plan)}`)).data?.[0]?.id as string | undefined;
const iso = (s: number) => new Date(s * 1000).toISOString();
const DEAD = ["canceled", "incomplete_expired"];

/* Copies a subscription as it is at Stripe into the database. Returns the plan if it is running. */
async function sync(id: string, refunded?: number): Promise<string | null> {
  const s = await stripe("subscriptions/" + id), item = s.items?.data?.[0], plan = planOf(item?.price?.lookup_key), user = s.metadata?.user_id;
  if (s.metadata?.app !== "timecode" || !plan || !/^[0-9a-f-]{36}$/i.test(user || "")) return null;
  if (s.status === "incomplete") return null;  // not paid yet
  const have = (await (await db(`subscriptions?select=subscription_id,status&user_id=eq.${user}`)).json())[0];
  if (have && have.subscription_id !== s.id && DEAD.includes(s.status)) return null;  // an old one ending does not touch the newer one
  let next: string | null = null;
  if (s.schedule) {
    const sc = await stripe("subscription_schedules/" + s.schedule).catch(() => null), last = sc?.phases?.at(-1);
    if (last && last.start_date * 1000 > Date.now()) { const pr = await stripe("prices/" + last.items[0].price).catch(() => null); next = planOf(pr?.lookup_key) || null; if (next === plan) next = null; }
  }
  const r = await db("subscriptions?on_conflict=user_id", {
    method: "POST", headers: { Prefer: "resolution=merge-duplicates,return=minimal" },
    body: JSON.stringify({
      user_id: user, plan, status: s.status, customer: s.customer, subscription_id: s.id, price_pence: item.price.unit_amount, started_at: iso(s.start_date || s.created),
      period_start: iso(item.current_period_start ?? s.current_period_start), period_end: iso(item.current_period_end ?? s.current_period_end),
      cancelling: s.cancel_at_period_end === true || !!s.cancel_at, next_plan: next, updated_at: new Date().toISOString(),
      ...(refunded ? { refunded_pence: refunded } : have?.subscription_id !== s.id ? { refunded_pence: null } : {}),
    }),
  });
  if (!r.ok) {
    const why = await r.json().catch(() => ({}));
    if (why.code === "23503") return null;  // the account has been deleted
    console.error("subscription not saved", r.status, why.code); throw new Error("save_failed");
  }
  return s.status === "active" || s.status === "trialing" ? plan : null;
}

const day = (d: string) => new Date(d).toLocaleDateString("en-GB", { day: "numeric", month: "long", year: "numeric", timeZone: "Europe/London" });
const money = (p: number) => "£" + (p % 100 ? (p / 100).toFixed(2) : String(p / 100));
export function letter(m: Any, due?: number) {
  const P = PLAN[keyOf(m.plan)] || { name: m.plan, year: "", has: "" }, price = money(m.price_pence), end = day(m.period_end), until = day(new Date(Date.parse(m.period_start) + 14 * 864e5).toISOString());
  const how = "To cancel, open Timecode, go to Settings > Manage plan and press Cancel plan. You can also email support@timecodelog.com.";
  const refund = `You can cancel until ${until} without giving a reason and get your money back in full.`;
  const next = m.next_plan && PLAN[keyOf(m.next_plan)] ? PLAN[keyOf(m.next_plan)] : P;
  const bill = `Your ${next.name} plan renews on ${end}. ${due != null ? money(due) : price} will be taken from your saved payment method. It then runs for another 12 months.`;
  const k: Record<string, [string, string[]]> = {
    plan: [`Your Timecode ${P.name} plan`, [`Your ${P.name} plan is active. It includes ${P.has}.`, `Price: ${price} a year. It renews every year on the same date, next on ${end}, until you cancel. We email you about 30 days and 7 days before each renewal.`, refund, how, "Timecode is provided by Julian Classen, trading as Timecode, United Kingdom."]],
    renewed: [`Your Timecode ${P.name} plan has renewed`, [`Your ${P.name} plan renewed on ${day(m.period_start)} for another 12 months, for ${price}. It next renews on ${end}.`, `Your right to cancel: ${refund.charAt(0).toLowerCase() + refund.slice(1)}`, how]],
    soon: [`Your Timecode plan renews on ${end}`, [bill, "If you want to keep it, you don't need to do anything.", how]],
    week: [`Reminder: your Timecode plan renews on ${end}`, [bill, "If you want to keep it, you don't need to do anything.", how]],
    cancelled: ["Your Timecode plan is cancelled", [`Your ${P.name} plan will not renew and no more payments will be taken. You can use it until ${end}. After that your account goes back to Free and you keep all your matches.`]],
    refunded: ["Your Timecode plan has ended", [`Your ${P.name} plan is cancelled and has ended. We have refunded ${money(m.refunded_pence || 0)} to your original payment method. It usually arrives within 5 to 10 days.`, "Your account is back on Free and you keep all your matches."]],
  };
  const [title, lines] = k[String(m.kind).startsWith("plan_") ? "plan" : m.kind];
  return {
    from: "Timecode <no-reply@timecodelog.com>", reply_to: "support@timecodelog.com", to: [m.email], subject: title,
    text: [title, ...lines, "Terms: https://timecodelog.com/terms.html"].join("\n\n"),
    html: `<div style="background:#f6f6f5;padding:32px 16px;font-family:'IBM Plex Sans',-apple-system,'Segoe UI',Arial,sans-serif;color:#191919">
  <div style="max-width:440px;margin:0 auto;background:#ffffff;border:1px solid #e2e2df;border-radius:12px;padding:32px 28px">
    <img src="${LIVE}icons/icon-512.png" width="56" height="56" alt="Timecode" style="display:block;width:56px;height:56px;margin:0 auto;border:0;border-radius:12px">
    <h1 style="font-size:20px;line-height:1.3;font-weight:600;text-align:center;margin:24px 0 16px">${title}</h1>
    ${lines.map((l) => `<p style="font-size:15px;line-height:1.55;color:#3f3f3c;margin:0 0 14px">${l.replace("Settings > Manage", "Settings &gt; Manage")}</p>`).join("\n    ")}
    <p style="font-size:13px;line-height:1.55;color:#8a8a86;margin:22px 0 0"><a href="${LIVE}terms.html" style="color:#8a8a86">Terms of Service</a></p>
  </div>
</div>`,
  };
}
async function mail() {
  const due = await rpc("claim_plan_mails", {}); let sent = 0;
  for (const m of due) {
    let ok = false;
    try {
      let next: number | undefined;
      if (m.kind === "soon" || m.kind === "week") next = (await stripe("invoices/create_preview", { subscription: m.subscription_id }).catch(() => null))?.amount_due;
      const r = await fetch("https://api.resend.com/emails", { method: "POST", headers: { Authorization: "Bearer " + env("RESEND_API_KEY"), "Content-Type": "application/json" }, body: JSON.stringify(letter(m, next)) });
      ok = r.ok; if (!ok) console.error("resend", r.status, (await r.text()).slice(0, 200));
    } catch (e) { console.error("mail", String(e)); }
    if (ok) sent++;
    else await db(`plan_mails?subscription_id=eq.${m.subscription_id}&kind=eq.${m.kind}&period_end=eq.${encodeURIComponent(m.period_end)}`, { method: "DELETE" });  // tried again within the hour
  }
  return sent;
}
const mailSoon = () => mail().catch((e) => console.error("mail", String(e)));

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  try {
    if (!env("STRIPE_SECRET_KEY")) return json({ error: "no_key" }, 500);
    const b = await req.json().catch(() => ({}));
    if (b.action === "mail") return json({ ok: true, sent: await mail() });

    /* Stripe, or the app when the buyer comes back */
    const id = String(b?.data?.object?.id || b.session || "");
    if (id) {
      try {
        let sub = /^sub_[A-Za-z0-9]+$/.test(id) ? id : "";
        if (/^cs_[A-Za-z0-9_]+$/.test(id)) { const s = await stripe("checkout/sessions/" + id); if (s.metadata?.app === "timecode" && s.status === "complete") sub = s.subscription || ""; }
        if (!sub) return json({ ok: false });
        const plan = await sync(sub); await mailSoon();
        return json({ ok: !!plan, plan });
      } catch (e) { if (e instanceof StripeError && e.status === 404) return json({ ok: false }); throw e; }
    }

    /* the signed-in person */
    const who = await fetch(env("SUPABASE_URL") + "/auth/v1/user", { headers: { apikey: env("SUPABASE_ANON_KEY"), Authorization: req.headers.get("Authorization") || "" } });
    if (!who.ok) return json({ error: "not_signed_in" }, 401);
    const user = await who.json(), site = req.headers.get("Origin") === new URL(TEST).origin ? TEST : LIVE;
    if ((await rpc("is_paid", { uid: user.id })) !== true) return json({ error: "not_available" }, 403);
    const row = (await (await db(`subscriptions?select=*&user_id=eq.${user.id}`)).json())[0], on = row?.subscription_id && !DEAD.includes(row.status);
    const portal = async (flow: Record<string, string> = {}) => {
      const conf = (await stripe("billing_portal/configurations?active=true&limit=20")).data.find((c: Any) => c.metadata?.app === "timecode");
      return (await stripe("billing_portal/sessions", { customer: row.customer, return_url: site + "?plan=back", ...(conf ? { configuration: conf.id } : {}), ...flow })).url;
    };

    if (b.action === "checkout") {
      if (!["basic", "pro"].includes(b.plan)) return json({ error: "bad_plan" }, 400);
      if (b.consent !== true) return json({ error: "consent_needed" }, 400);
      if (row?.plan === "team" && !row.subscription_id && !DEAD.includes(row.status)) return json({ error: "on_team" }, 409);
      const price = await priceId(b.plan); if (!price) return json({ error: "stripe_error" }, 502);
      if (on) {  // switching: Stripe shows what is due and asks to confirm
        const s = await stripe("subscriptions/" + row.subscription_id);
        if (s.items.data[0].price.id === price && !s.schedule) return json({ error: "same_plan" }, 409);
        if (s.schedule) await stripe(`subscription_schedules/${s.schedule}/release`, {});
        if (s.items.data[0].price.id === price) { await sync(s.id); return json({ ok: true }); }  // back to the current plan: the planned switch is dropped
        if (s.cancel_at_period_end) await stripe("subscriptions/" + s.id, { cancel_at_period_end: "false" });
        return json({ url: await portal({ "flow_data[type]": "subscription_update_confirm", "flow_data[subscription_update_confirm][subscription]": s.id, "flow_data[subscription_update_confirm][items][0][id]": s.items.data[0].id, "flow_data[subscription_update_confirm][items][0][price]": price, "flow_data[subscription_update_confirm][items][0][quantity]": "1", "flow_data[after_completion][type]": "redirect", "flow_data[after_completion][redirect][return_url]": site + "?plan=back" }) });
      }
      const P = PLAN[keyOf(b.plan)], meta = { app: "timecode", user_id: user.id, plan: b.plan, consent_at: new Date().toISOString() }, form: Record<string, string> = {
        mode: "subscription", "adaptive_pricing[enabled]": "false", "line_items[0][price]": price, "line_items[0][quantity]": "1", client_reference_id: user.id,
        ...(row?.customer ? { customer: row.customer } : { customer_email: user.email || "" }),
        "custom_text[submit][message]": `You pay ${P.year} today and every year after that until you cancel. We email you about 30 days and 7 days before each renewal. Cancel within 14 days of paying for a full refund.`,
        success_url: site + "?paid={CHECKOUT_SESSION_ID}", cancel_url: site,
      };
      for (const [k, v] of Object.entries(meta)) { form[`metadata[${k}]`] = v; form[`subscription_data[metadata][${k}]`] = v; }
      return json({ url: (await stripe("checkout/sessions", form)).url });
    }

    if (!on) return json({ error: "no_plan" }, 409);
    if (b.action === "billing") return json({ url: await portal() });
    if (b.action === "resume") {
      await stripe("subscriptions/" + row.subscription_id, { cancel_at_period_end: "false" });
      await db(`plan_mails?subscription_id=eq.${row.subscription_id}&kind=eq.cancelled`, { method: "DELETE" });
      await sync(row.subscription_id); return json({ ok: true });
    }
    if (b.action === "cancel") {
      const s = await stripe("subscriptions/" + row.subscription_id), item = s.items.data[0], start = (item.current_period_start ?? s.current_period_start) as number;
      if (b.refund === true) {
        if (Date.now() / 1000 > start + 14 * 86400) return json({ error: "too_late" }, 409);
        // everything paid since this period began, then the plan ends now
        const inv = await stripe(`invoices?subscription=${s.id}&status=paid&limit=10&expand[]=data.payments`); let back = 0;
        for (const i of inv.data) {
          if (i.created < start - 3600 || !(i.amount_paid > 0)) continue;
          for (const p of i.payments?.data || []) {
            const pi = p.payment?.payment_intent; if (!pi || p.status !== "paid") continue;
            try { await stripe("refunds", { payment_intent: typeof pi === "string" ? pi : pi.id, reason: "requested_by_customer" }, "POST", "refund-" + p.id); }
            catch (e) { if (!(e instanceof StripeError && e.code === "charge_already_refunded")) throw e; }
            back += p.amount_paid;
          }
        }
        if (!back) { console.error("nothing to refund", s.id); return json({ error: "stripe_error" }, 502); }
        if (s.schedule) await stripe(`subscription_schedules/${s.schedule}/release`, {});
        await stripe("subscriptions/" + s.id, undefined, "DELETE");
        await sync(s.id, back); await mailSoon(); return json({ ok: true, refunded: back });
      }
      if (s.schedule) await stripe(`subscription_schedules/${s.schedule}/release`, {});
      await stripe("subscriptions/" + s.id, { cancel_at_period_end: "true" });
      await sync(s.id); await mailSoon(); return json({ ok: true });
    }
    return json({ error: "bad_request" }, 400);
  } catch (e) {
    if (e instanceof StripeError) return json({ error: "stripe_error" }, 502);
    console.error(String(e)); return json({ error: "server_error" }, 500);
  }
});
