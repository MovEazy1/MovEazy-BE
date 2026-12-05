/**
 * Apply partner_notification_kinds.sql (PGlite) over a partner_notifications
 * table carrying the check exactly as production had it on 2026-12-05, and
 * check: the three kinds the code sends but the check refused now go in,
 * every kind allowed before still does, unknown kinds are still refused, and
 * the file is safe to run twice. Also: every kind any SQL file inserts is allowed.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync, readdirSync } from "node:fs";

const dir = new URL("../", import.meta.url);
const file = (name) => readFileSync(new URL(name, dir), "utf8");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};

// Production's check on 2026-12-05 (read from pg_constraint).
const LIVE = ["building_assigned", "building_visit", "deal", "group_added", "group_joined", "lead_request", "leads_assigned",
  "list_done", "list_opened", "listing_assigned", "location_decided", "location_request", "milestone", "moveazy_sent",
  "plan_approved", "plan_rejected", "pool_interest", "pool_unlocked", "referral", "reminder", "society", "society_lead",
  "sold_out_decided", "sold_out_request", "storefront_lead", "storefront_like", "storefront_visit", "tenant_liked",
  "visit_assigned", "visit_coming", "visit_reminder", "visit_update", "website_lead", "website_teaser"];
const MISSING = ["follow_ups", "lead_removed", "listing_live"];

const db = new PGlite();
await db.exec(`
  create table public.partner_notifications (
    id bigserial primary key, broker_id uuid, kind text not null, title text, body text, link text,
    created_at timestamptz default now(), read_at timestamptz,
    constraint partner_notifications_kind_check check (kind = any ('{${LIVE.join(",")}}'::text[])));
  insert into public.partner_notifications (kind, title) values ('deal', 'old row');
`);

const tryKind = async (k) => {
  try { await db.query(`insert into public.partner_notifications (kind, title) values ($1, 't')`, [k]); return true; }
  catch { return false; }
};

console.log("before the fix");
for (const k of MISSING) check(!(await tryKind(k)), `'${k}' is refused (the bug)`);

await db.exec(file("partner_notification_kinds.sql"));
console.log("after the fix");
for (const k of MISSING) check(await tryKind(k), `'${k}' goes in`);
for (const k of LIVE) if (!(await tryKind(k))) check(false, `'${k}' still allowed`);
check(true, `all ${LIVE.length} kinds allowed before are still allowed`);
check(!(await tryKind("nonsense")), "an unknown kind is still refused");

await db.exec(file("partner_notification_kinds.sql"));
check(await tryKind("follow_ups") && !(await tryKind("nonsense")), "running it twice changes nothing");

// Every literal kind any migration inserts must be allowed.
const sent = new Set();
for (const f of readdirSync(dir).filter((n) => n.endsWith(".sql"))) {
  const sql = file(f);
  for (const m of sql.matchAll(/insert into public\.partner_notifications\s*\([^)]*\)\s*(?:values\s*\(|select)\s*[^,]+,\s*'([a-z_]+)'/g)) sent.add(m[1]);
}
const refused = [];
for (const k of sent) if (!(await tryKind(k))) refused.push(k);
check(sent.size > 20 && refused.length === 0, `every kind the SQL files send is allowed (${sent.size} found)`, refused.join(", "));

console.log(passed ? "\nALL CHECKS PASSED" : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
