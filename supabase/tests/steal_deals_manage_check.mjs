/**
 * Apply steal_deals_manage.sql (PGlite, in-process) over the deals files and check:
 *   - a flat rented mid-week stays, and adding / removing others still works;
 *   - only a live flat can be newly added;
 *   - add and remove touch only the flats named, in that week;
 *   - a City Inventory Head sees and changes their cities only (deals, numbers, people);
 *   - tenants and signed-out visitors can call none of it; the file re-applies.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const file = (n) => readFileSync(new URL(`../${n}`, import.meta.url), "utf8").replace(/\r\n/g, "\n").replace(/create extension if not exists "pgcrypto";/g, "");
const cut = (n, start) => { const s = file(n); const at = s.indexOf(start); if (at < 0) throw new Error(`${start} not in ${n}`); return s.slice(at, s.indexOf("$$;", at) + 3); };
const PRELUDE = readFileSync(new URL("./owner_check.mjs", import.meta.url), "utf8").split("const PRELUDE = `")[1].split("`;")[0];

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};
const db = new PGlite();
async function as(who, sql) {
  await db.exec(`reset role; select set_config('test.uid', '', false), set_config('test.email', '${who.email ?? ""}', false),
    set_config('test.staff', '${who.staff ? "on" : ""}', false), set_config('test.super', '', false),
    set_config('test.scopes', '${who.scopes ?? ""}', false); set role ${who.role ?? "authenticated"};`);
  try { return { v: Object.values((await db.query(sql)).rows[0] ?? {})[0], error: "" }; } catch (e) { return { v: null, error: e.message }; } finally { await db.exec("reset role"); }
}
const agent = { email: "agent@moveazy.co.in", staff: true };
const head = { email: "head@moveazy.co.in", staff: true, scopes: "crm.properties.write" };
const tenant = { email: "t@example.com" };
const anon = { role: "anon" };
const ids = (r) => (r.v?.steal ?? []).map((x) => x.property_id).sort().join();

await db.exec(PRELUDE);
await db.exec(file("inventory_schema.sql"));
await db.exec(`alter table public.inventory
  add column if not exists nearby_areas text[], add column if not exists landmark text, add column if not exists latitude double precision,
  add column if not exists longitude double precision, add column if not exists max_flatmates int, add column if not exists gender_pref text,
  add column if not exists occupants_allowed text[], add column if not exists maintenance numeric, add column if not exists floor_number int,
  add column if not exists total_floors int, add column if not exists lifestyle text[], add column if not exists house_rules text[],
  add column if not exists is_verified boolean default false, add column if not exists full_address text;
alter table public.admin_roles add column if not exists cities text[] not null default '{}';
insert into public.admin_roles (email, role, scopes, cities) values ('head@moveazy.co.in', 'city_inventory_head', '{crm.properties.write}', '{Bengaluru}');
create table public.lead_intake (lead_key text primary key, crm_client_id uuid);
create table public.visit_bookings (id uuid primary key default gen_random_uuid(), user_id uuid, property_id text, slot_at timestamptz, status text default 'scheduled', created_at timestamptz default now());
create table public.deal_events (id bigint generated always as identity, lead_key text, client_id uuid, deal text, deal_key date, property_id text, kind text, at timestamptz default now());`);
// deal_standards.sql has the real one; what it says is not what this checks.
await db.exec("create function public.deal_reason(p text) returns text language sql stable as $$ select null::text $$");
await db.exec(file("find_deals.sql"));
await db.exec(`alter table public.day_deals add column city text not null default 'Bengaluru'; alter table public.day_deals drop constraint day_deals_pkey;
alter table public.day_deals add primary key (day, kind, city);
drop function public.deals_feed(); drop function public.crm_deals(date, date, date); drop function public.crm_deal_steal_set(date, text[]);
drop function public.crm_deal_steal_add_kind(date, text); drop function public.crm_deal_day_set(date, text, text);`);
for (const f of ["normalize_city", "deal_city", "crm_city_ok", "deals_feed", "crm_deals", "crm_deal_steal_set", "crm_deal_steal_add", "crm_deal_steal_add_kind", "crm_deal_day_set"])
  await db.exec(cut("multi_city.sql", `create or replace function public.${f}(`));
for (const f of ["crm_deal_stats", "crm_deal_people"]) await db.exec(cut("find_deals_tracking.sql", `create or replace function public.${f}(`));
await db.exec(cut("city_inventory_head.sql", "create or replace function public.crm_is_inventory_head("));
for (const [id, type, city, status] of [["B1", "2 BHK", "Bengaluru", "published"], ["B2", "1 BHK", "Bengaluru", "published"], ["B3", "2 BHK", "Bengaluru", "published"],
  ["BP", "2 BHK", "Bengaluru", "paused"], ["M1", "2 BHK", "Mumbai", "published"], ["M2", "1 BHK", "Mumbai", "published"]])
  await db.exec(`insert into public.inventory (property_id, posted_by, area, rent, status, flat_type, city) values ('${id}', 'owner', 'HSR', 30000, '${status}', '${type}', '${city}')`);

console.log("\nthe bug, before this file");
await as(agent, "select public.crm_deal_steal_set(public.deal_this_monday(), '{B1,B2}', 'Bengaluru')");
await as(agent, "select public.crm_deal_steal_set(public.deal_this_monday(), '{M1}', 'Mumbai')");
await db.exec("update public.inventory set status = 'rented' where property_id = 'B1'");
check(/isn't a live flat/.test((await as(agent, "select public.crm_deal_steal_add(null, 'B3')")).error), "a rented flat in the week blocked every add");

await db.exec(file("steal_deals_manage.sql"));
await db.exec(file("steal_deals_manage.sql"));
check(true, "steal_deals_manage.sql applies, and re-applies over itself");

console.log("\nafter it");
let r = await as(agent, "select public.crm_deal_steal_add(null, 'B3')");
check(ids(r) === "B1,B2,B3", "a flat is added; the rented one stays", r.error || ids(r));
check(r.v?.steal.find((x) => x.property_id === "B3")?.added_by === agent.email, "who added it is kept");
r = await as(anon, "select public.deals_feed('Bengaluru')");
check(r.v?.steal.length === 3 && r.v.steal.find((x) => x.listing.property_id === "B1")?.rented === true, "customers see it marked rented", r.error);
r = await as(agent, "select public.crm_deal_steal_add(null, 'B3')");
check(ids(r) === "B1,B2,B3", "adding twice changes nothing", r.error);
check(/live flat/.test((await as(agent, "select public.crm_deal_steal_add(null, 'BP')")).error), "a paused flat isn't taken");
check(/live flat/.test((await as(agent, "select public.crm_deal_steal_add(null, 'NOPE')")).error), "nor one that doesn't exist");
r = await as(agent, "select public.crm_deal_steal_remove(null, '{B2}', 'Bengaluru')");
check(ids(r) === "B1,B3", "a live flat is taken out, the rented one stays", r.error || ids(r));
r = await as(agent, "select public.crm_deal_steal_remove(null, '{B1,M1}', 'Bengaluru')");
check(ids(r) === "B3" && ids(await as(agent, "select public.crm_deals(null, null, null, 'Mumbai')")) === "M1", "the rented one can go too; another city's flat is untouched", r.error);
check(/live flat/.test((await as(agent, "select public.crm_deal_steal_add(null, 'B1')")).error), "once out, a rented flat can't come back");
r = await as(agent, "select public.crm_deal_steal_add(public.deal_this_monday() + 7, 'B2')");
check(ids(r) === "B2" && ids(await as(agent, "select public.crm_deals(null, null, null, 'Bengaluru')")) === "B3", "next week is its own list", r.error);
r = await as(agent, "select public.crm_deal_steal_set(public.deal_this_monday(), '{B3,B2}', 'Bengaluru')");
check(ids(r) === "B2,B3", "setting the whole week still works", r.error);
await db.exec("update public.inventory set status = 'rented' where property_id = 'B3'");
r = await as(agent, "select public.crm_deal_steal_add_kind(null, '1bhk', 'Bengaluru')");
check(ids(r) === "B2,B3", "add all of a type works with a rented flat in the week", r.error);

console.log("\nCity Inventory Head (Bengaluru)");
await db.exec("update public.inventory set status = 'published' where property_id = 'B1'");
r = await as(head, "select public.crm_deal_steal_add(null, 'B1')");
check(ids(r) === "B1,B2,B3", "adds a flat in their city", r.error);
r = await as(head, "select public.crm_deal_steal_remove(null, '{B1}', 'Bengaluru')");
check(ids(r) === "B2,B3", "takes one out", r.error);
for (const [sql, why] of [
  ["public.crm_deals(null, null, null, 'Mumbai')", "see Mumbai's"], ["public.crm_deal_steal_add(null, 'M2')", "add to Mumbai's"],
  ["public.crm_deal_steal_remove(null, '{M1}', 'Mumbai')", "remove from Mumbai's"], ["public.crm_deal_steal_set(public.deal_this_monday(), '{M2}', 'Mumbai')", "set Mumbai's week"],
  ["public.crm_deal_steal_set(public.deal_this_monday(), '{M2}')", "set it by leaving the city out"],
  ["public.crm_deal_steal_add_kind(null, '1bhk', 'Mumbai')", "add all in Mumbai"], ["public.crm_deal_day_set(current_date, '2bhk', 'M1', 'Mumbai')", "set Mumbai's Deal of the Day"],
  ["public.crm_deal_people('steal', public.deal_this_monday(), 'M1')", "see who liked a Mumbai flat"]]) {
  r = await as(head, `select ${sql}`);
  check(/don't work Mumbai/.test(r.error), `can't ${why}`, r.error || "allowed");
}
check(ids(await as(agent, "select public.crm_deals(null, null, null, 'Mumbai')")) === "M1", "Mumbai's week is as it was");
const flats = async (who) => ((await as(who, "select public.crm_deal_stats('steal', public.deal_this_monday(), public.deal_this_monday())")).v?.flats ?? []).map((f) => f.property_id).sort().join();
check((await flats(head)) === "B2,B3" && (await flats(agent)) === "B2,B3,M1", "numbers: the head's cities only; others all", await flats(head));
r = await as(head, "select public.crm_deal_people('steal', public.deal_this_monday(), 'B2')");
check(!r.error && Array.isArray(r.v), "who liked a flat of theirs: yes", r.error);
check(!(await as(head, "select public.crm_deal_day_set(current_date, '1bhk', 'B2', 'Bengaluru')")).error, "Deal of the Day in their city: as before");

console.log("\neveryone else");
for (const who of [tenant, anon]) {
  const all = await Promise.resolve().then(async () => {
    const out = [];
    for (const sql of ["public.crm_deals(null, null, null, 'Bengaluru')", "public.crm_deal_steal_add(null, 'B1')", "public.crm_deal_steal_remove(null, '{B2}', 'Bengaluru')"]) out.push(Boolean((await as(who, `select ${sql}`)).error));
    return out;
  });
  check(all.every(Boolean), `${who.role ? "a signed-out visitor" : "a tenant"} can't see or change the CRM's list`);
}
console.log(passed ? "\nALL CHECKS PASSED" : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
