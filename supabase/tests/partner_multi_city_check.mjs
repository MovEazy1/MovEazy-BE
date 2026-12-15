/**
 * Apply partner_multi_city.sql (PGlite) over multi_city.sql's setup and check
 * a partner with extra cities: the CRM sets them (managers only, logged), and
 * they unlock leads, flats (each at its city's share), flat assignment and the
 * highest Premium price; a single-city partner is unchanged; HSR Extension is
 * back on Bengaluru's pickers.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED TO APPLY: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const file = (name) => readFileSync(new URL(`../${name}`, import.meta.url), "utf8").replace(/create extension if not exists "pgcrypto";/g, "");
const ownerCheck = readFileSync(new URL("./owner_check.mjs", import.meta.url), "utf8");
const PRELUDE = ownerCheck.split("const PRELUDE = `")[1].split("`;")[0];

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};
async function as(db, who, sql) {
  await db.exec(`reset role; select set_config('test.uid', '${who.uid ?? ""}', false), set_config('test.email', '${who.email ?? ""}', false),
    set_config('test.staff', '${who.staff ? "on" : ""}', false), set_config('test.super', '${who.super ? "on" : ""}', false),
    set_config('test.scopes', '${who.scopes ?? ""}', false); set role ${who.role ?? "authenticated"};`);
  try { return { rows: (await db.query(sql)).rows, error: null }; } catch (e) { return { rows: null, error: e }; } finally { await db.exec("reset role"); }
}
const one = (r) => (r.rows?.[0] ? Object.values(r.rows[0])[0] : undefined);
const q = async (db, sql) => (await db.query(sql)).rows;
const val = async (db, sql) => Object.values((await q(db, sql))[0] ?? {})[0];

const U = (n) => `d1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const BLR = { uid: U(1), email: "blr@broker.in" };
const MUM = { uid: U(2), email: "mum@broker.in" };
const NEW = { uid: U(3), email: "new@broker.in" };
const T1 = U(11); const T2 = U(12);
const SUPER = { uid: U(20), email: "boss@moveazy.co.in", staff: true, super: true, scopes: "partners.manage,crm.properties.write" };
const MUMSTAFF = { uid: U(21), email: "mumbai@moveazy.co.in", staff: true };
const ALLSTAFF = { uid: U(22), email: "all@moveazy.co.in", staff: true, scopes: "partners.manage" };

const db = new PGlite();
await db.exec(PRELUDE);
await db.exec(file("inventory_schema.sql"));
await db.exec(`alter table public.inventory add column if not exists maintenance numeric, add column if not exists floor_number int,
  add column if not exists total_floors int, add column if not exists broker_id uuid, add column if not exists owner_id uuid,
  add column if not exists partner_visible boolean not null default true, add column if not exists rent_flag text,
  add column if not exists nearby_areas text[] default '{}', add column if not exists latitude numeric, add column if not exists longitude numeric,
  add column if not exists property_type text;`);
await db.exec(`insert into public.inventory (property_id, posted_by, area, rent, status, flat_type, city) values
  ('MZ-B1', 'owner', 'HSR', 30000, 'published', '2 BHK', 'Bangalore'),
  ('MZ-B2', 'owner', 'Koramangala', 22000, 'published', '1 BHK', null);`);
await db.exec(file("areas.sql"));
await db.exec(file("program_settings.sql"));
await db.exec(file("deal_standards.sql"));
await db.exec(file("find_deals.sql"));
await db.exec(`
alter table public.user_requirements add column if not exists localities text[] default '{}';
alter table public.crm_clients add column if not exists created_at timestamptz default now();
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid, actor_email text default '', type text default 'note',
  body text default '', meta jsonb default '{}', created_at timestamptz default now());
create table public.lead_intake (lead_key text primary key, prefs jsonb not null default '{}', crm_client_id uuid);
alter table public.crm_clients enable row level security;
grant select, insert, update, delete on public.crm_clients to authenticated;
create policy "crm read clients" on public.crm_clients for all to authenticated using (public.is_crm_staff()) with check (public.is_crm_staff());
create table public.broker_partners (user_id uuid primary key, name text not null default '', phone text not null default '', email text not null default '',
  agency text not null default '', status text not null default 'pending', approved_at timestamptz, approved_by text not null default '',
  joined_via_group uuid, referral_code text, referred_by text, client_share_pct numeric, created_at timestamptz default now(), updated_at timestamptz default now());
create table public.partner_program_settings (id int primary key, auto_approve boolean);
insert into public.partner_program_settings values (1, true);
create table public.partner_tiers (tier text primary key, label text, is_free boolean, price_monthly int, trial_price int, description text);
insert into public.partner_tiers values ('moveazy_inventory', 'Premium', false, 1499, 1499, ''), ('broker_network', 'Network', true, 0, 0, '');
create table public.partner_entitlements (user_id uuid, tier text, ends_at timestamptz);
create function public.partner_has_tier(t text) returns boolean language sql stable as $$ select true $$;
create function public.is_approved_partner() returns boolean language sql stable security definer as $$
  select exists (select 1 from public.broker_partners where user_id = auth.uid() and status = 'approved') $$;
create table public.partner_groups (id uuid primary key default gen_random_uuid(), name text, city text not null default 'Bengaluru', created_by uuid);
create table public.partner_listings (property_id text primary key, broker_id uuid, mapped_by text not null default '', prev_broker_id uuid, updated_at timestamptz default now());
create table public.partner_platform_shares (property_id text primary key, share_pct numeric);
create table public.partner_group_shares (property_id text, group_id uuid, share_pct numeric);
create table public.partner_group_members (group_id uuid, user_id uuid);
create table public.partner_pool_unlocks (partner_id uuid, property_id text);
create table public.partner_location_requests (property_id text, requested_by uuid, status text);
create table public.partner_notifications (broker_id uuid, kind text, title text, body text, link text);
create table public.partner_lead_requests (id uuid primary key, broker_id uuid, prefs jsonb default '{}', status text default 'open', lead_count int default 10);
create table public.partner_lead_assignments (id uuid primary key default gen_random_uuid(), request_id uuid, client_id uuid, broker_id uuid, assigned_by text default '');
create function public.moveazy_lead_pool()
returns table (client_id uuid, name text, phone text, localities text[], flat_types text[], budget_min numeric, budget_max numeric,
               move_in_raw text, move_in date, brokers int, active_at timestamptz)
language sql stable as $$ select c.id, c.name, c.phone, '{}'::text[], '{}'::text[], null::numeric, null::numeric, '', null::date, 0, now() from public.crm_clients c $$;
`);
// Baseline partner functions, from the repo (their live versions).
const grab = (f, name, line) => {
  const s = readFileSync(new URL(`../${f}`, import.meta.url), "utf8").replace(/\r\n/g, "\n");
  const all = [...s.matchAll(new RegExp(`create or replace function public\\.${name}\\(`, "g"))].map((m) => m.index);
  const i = line ? all.find((x) => s.slice(0, x).split("\n").length === line) : all[0];
  return s.slice(i, s.indexOf("\n$$;", i) + 4);
};
await db.exec(grab("lead_intake.sql", "normalize_mobile"));
await db.exec(grab("partner_schema.sql", "partner_register"));
await db.exec(grab("partner_group_privacy.sql", "partner_inventory", 18));
await db.exec(grab("partner_moveazy_leads.sql", "lead_candidates", 739));
await db.exec(`create table public.crm_clients_dummy (x int);`);

await db.exec(file("multi_city.sql"));
await db.exec(file("multi_city.sql"));
check(true, "multi_city.sql applies");

// Brokers, tenants, flats and prices as multi_city_check leaves them (the parts these checks need).
await db.exec(`select set_config('test.uid', '', false);
  insert into public.inventory (property_id, posted_by, area, rent, status, flat_type) values ('MZ-M1', 'owner', 'Powai', 45000, 'published', '2 BHK'),
    ('MZ-P1', 'owner', 'Baner', 25000, 'published', '1 BHK');
  insert into auth.users (id, email) values ('${BLR.uid}', '${BLR.email}'), ('${MUM.uid}', '${MUM.email}'), ('${NEW.uid}', '${NEW.email}');
  insert into public.broker_partners (user_id, name, phone, status, city) values ('${BLR.uid}', 'Blr Broker', '9100000001', 'approved', 'Bengaluru'),
    ('${MUM.uid}', 'Mum Broker', '9100000002', 'approved', 'Mumbai'), ('${NEW.uid}', 'New Broker', '9100000003', 'approved', 'Bengaluru');
  insert into public.crm_clients (id, name, phone, city) values ('c1111111-0000-0000-0000-000000000001', 'Asha', '9000000001', 'Bengaluru'),
    ('c1111111-0000-0000-0000-000000000003', 'Meera', '9000000003', 'Mumbai'), ('c1111111-0000-0000-0000-000000000004', 'Neel', '9000000004', 'Pune');
  update public.areas set active = false, updated_at = '2026-12-01' where city = 'Bengaluru' and lower(name) = 'hsr extension';`);
let r = await as(db, ALLSTAFF, `select public.admin_set_program_settings('{"city": "Mumbai", "premiumPrice": 2999, "propertyShare": 40}')`);
check(!r.error, "Mumbai: ₹2,999 and a 40% share", r.error?.message);
const blrShare = Number(await val(db, "select property_share from public.city_program('Bengaluru')"));

await db.exec(file("partner_multi_city.sql"));
check((await val(db, "select active from public.areas where city = 'Bengaluru' and lower(name) = 'hsr extension'")) === true, "HSR Extension is back on Bengaluru's list");
await db.exec(`update public.areas set active = false, updated_at = '2026-12-20' where city = 'Bengaluru' and lower(name) = 'hsr extension'`);
await db.exec(file("partner_multi_city.sql"));
check(true, "partner_multi_city.sql applies, and re-applies over itself");
check((await val(db, "select active from public.areas where city = 'Bengaluru' and lower(name) = 'hsr extension'")) === false, "…and a later switch-off in the CRM stays off");

console.log("\none city, as before");
r = await as(db, BLR, "select public.partner_cities()");
check(one(r)?.join() === "Bengaluru", "a partner's cities: their own", JSON.stringify(one(r)));
r = await as(db, BLR, "select public.partner_me()");
check(one(r)?.cities?.join() === "Bengaluru" && one(r)?.price_city === "Bengaluru" && one(r)?.tiers?.moveazy_inventory?.price_monthly !== 2999, "partner_me: one city, its price");
r = await as(db, BLR, "select string_agg(property_id, ',' order by property_id) from public.partner_inventory()");
check(one(r) === "MZ-B1,MZ-B2", "only Bengaluru's flats", one(r));
r = await as(db, SUPER, `insert into public.partner_lead_assignments (client_id, broker_id, assigned_by) values ('c1111111-0000-0000-0000-000000000003', '${BLR.uid}', 'boss') returning id`);
check(r.error && /searching in Mumbai, and this partner works in Bengaluru/.test(r.error.message), "a Mumbai tenant can't be given to them", r.error?.message);

console.log("\nthe CRM gives extra cities");
r = await as(db, BLR, `select public.crm_partner_set_extra_cities('${BLR.uid}', '{Mumbai}')`);
check(r.error && /Not allowed/.test(r.error.message), "a partner can't give themself cities");
r = await as(db, MUMSTAFF, `select public.crm_partner_set_extra_cities('${BLR.uid}', '{Mumbai}')`);
check(Boolean(r.error), "nor can staff without partner-manage rights");
r = await as(db, ALLSTAFF, `select public.crm_partner_set_extra_cities('${BLR.uid}', '{Atlantis}')`);
check(r.error && /isn't one of the cities/.test(r.error.message), "not a city: refused", r.error?.message);
r = await as(db, ALLSTAFF, `select public.crm_partner_set_extra_cities('${BLR.uid}', '{pune,bombay,Bengaluru,"",Mumbai}')`);
check(one(r)?.join() === "Bengaluru,Mumbai,Pune", "Mumbai and Pune given: own city first, no repeats", JSON.stringify(one(r)) + (r.error?.message || ""));
check((await val(db, `select extra_cities::text from public.broker_partners where user_id = '${BLR.uid}'`)) === "{Mumbai,Pune}", "stored as the extra cities only");
check((await val(db, `select string_agg(changed_by || ':' || extra_cities::text, ';') from public.partner_city_log where user_id = '${BLR.uid}'`)) === "all@moveazy.co.in:{Mumbai,Pune}",
  "the change is logged, with who made it");
r = await as(db, MUMSTAFF, "select count(*)::int from public.partner_city_log");
check(one(r) === 1, "the CRM team can read the log");
r = await as(db, BLR, "select count(*)::int from public.partner_city_log");
check(one(r) === 0, "a partner can't");

console.log("\nextra cities unlock everything there");
r = await as(db, BLR, "select public.partner_me()");
check(one(r)?.city === "Bengaluru" && one(r)?.cities?.join() === "Bengaluru,Mumbai,Pune", "partner_me: home city and all their cities", JSON.stringify(one(r)?.cities));
check(one(r)?.tiers?.moveazy_inventory?.price_monthly === 2999 && one(r)?.price_city === "Mumbai", "Premium: the highest price of their cities (Mumbai's)",
  JSON.stringify(one(r)?.tiers?.moveazy_inventory));
r = await as(db, BLR, "select string_agg(property_id, ',' order by property_id) from public.partner_inventory()");
check(one(r) === "MZ-B1,MZ-B2,MZ-M1,MZ-P1", "flats of all three cities", one(r));
r = await as(db, BLR, "select jsonb_object_agg(property_id, brokerage_pct) from public.partner_inventory()");
check(Number(one(r)?.["MZ-M1"]) === 40 && Number(one(r)?.["MZ-B1"]) === blrShare, "each MovEazy flat at its own city's share (Mumbai 40%)", JSON.stringify(one(r)));
r = await as(db, MUM, "select string_agg(property_id, ',' order by property_id) from public.partner_inventory()");
check(one(r) === "MZ-M1", "a Mumbai-only partner still sees Mumbai's only", one(r));
r = await as(db, SUPER, `insert into public.partner_lead_assignments (client_id, broker_id, assigned_by) values ('c1111111-0000-0000-0000-000000000003', '${BLR.uid}', 'boss') returning id`);
check(!r.error, "a Mumbai tenant can now be given to them", r.error?.message);
r = await as(db, SUPER, `insert into public.partner_lead_assignments (client_id, broker_id, assigned_by) values ('c1111111-0000-0000-0000-000000000004', '${MUM.uid}', 'boss') returning id`);
check(r.error && /searching in Pune, and this partner works in Mumbai/.test(r.error.message), "…but not a Pune tenant to the Mumbai-only partner", r.error?.message);
await db.exec(`insert into public.partner_lead_requests (id, broker_id) values ('e1111111-0000-0000-0000-000000000002', '${BLR.uid}');`);
const cand = (await q(db, "select string_agg(name, ',' order by name) n from public.lead_candidates('e1111111-0000-0000-0000-000000000002')"))[0].n;
check(cand === "Asha,Neel", "lead requests: tenants of all their cities (Meera is already theirs)", cand);
r = await as(db, { ...SUPER, scopes: "crm.properties.write" }, `select public.crm_listing_set_partner('MZ-P1', '${BLR.uid}')`);
check(!r.error, "the CRM can give them a Pune flat", r.error?.message);
r = await as(db, { ...SUPER, scopes: "crm.properties.write" }, `select public.crm_listing_set_partner('MZ-P1', '${NEW.uid}')`);
check(r.error && /This flat is in Pune, and New Broker works in Bengaluru/.test(r.error.message), "…but not to a Bengaluru-only partner", r.error?.message);

console.log("\nmoving home city, taking cities away");
r = await as(db, ALLSTAFF, `select public.crm_partner_set_city('${BLR.uid}', 'Mumbai')`);
check(!r.error && (await val(db, `select extra_cities::text from public.broker_partners where user_id = '${BLR.uid}'`)) === "{Pune}",
  "home moved to Mumbai: Mumbai leaves the extra list", r.error?.message);
check((await val(db, `select count(*)::int from public.partner_city_log where user_id = '${BLR.uid}'`)) === 2, "…logged too");
r = await as(db, ALLSTAFF, `select public.crm_partner_set_extra_cities('${BLR.uid}', '{}')`);
check(one(r)?.join() === "Mumbai", "an empty list takes the extra cities away", JSON.stringify(one(r)));

console.log("\nwho can't");
r = await as(db, { role: "anon" }, "select public.partner_cities()");
check(Boolean(r.error), "signed out: no partner cities");
r = await as(db, BLR, "select public.lead_candidates_for_flats('" + BLR.uid + "')");
check(Boolean(r.error), "internal lead matching isn't callable");

console.log(passed ? "\nALL CHECKS PASSED" : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
