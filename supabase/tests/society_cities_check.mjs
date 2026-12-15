/**
 * Apply society_cities.sql (PGlite) over the live society files
 * (society_prospects.sql → society_areas.sql → society_partners.sql →
 * society_contacts_v2.sql) and stand-ins for the CRM, partner and city
 * tables, and check societies by city:
 *   - existing societies are Bengaluru's; the import files each row in its city;
 *   - the CRM list shows only the cities a team member works;
 *   - a partner sees and starts societies in their city only, and adds one
 *     only standing in their city (filed there);
 *   - tenants get the societies of the cities asked for (all when none);
 *   - asking for flats in a Mumbai society moves the tenant's city to Mumbai;
 *   - the new cities' areas are added once, not as chips.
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
const val = async (db, sql) => Object.values((await db.query(sql)).rows[0] ?? {})[0];

const U = (n) => `e1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const BLR = { uid: U(1), email: "blr@broker.in" };
const MUM = { uid: U(2), email: "mum@broker.in" };
const SUPER = { uid: U(20), email: "boss@moveazy.co.in", staff: true, super: true };
const MUMSTAFF = { uid: U(21), email: "mumbai@moveazy.co.in", staff: true };
const ALLSTAFF = { uid: U(22), email: "all@moveazy.co.in", staff: true };
const TENANT = { uid: U(30), email: "t@x.in" };
const ANON = { role: "anon" };

const db = new PGlite();
await db.exec(PRELUDE);
// Stand-ins: the city tables and helpers as multi_city.sql has them, and what the society files lean on.
await db.exec(`
create table public.cities (name text primary key, slug text unique not null, ncr boolean not null default false, sort int not null default 100, active boolean not null default true);
insert into public.cities values ('Bengaluru', 'bangalore', false, 10, true), ('Mumbai', 'mumbai', false, 20, true), ('Pune', 'pune', false, 40, true),
  ('Noida', 'noida', true, 50, true), ('Gurugram', 'gurugram', true, 60, true), ('Delhi', 'delhi', true, 70, true);
${file("multi_city.sql").match(/create or replace function public\.normalize_city[\s\S]*?\n\$\$;/)[0]}
alter table public.admin_roles add column cities text[] not null default '{}';
insert into public.admin_roles values ('mumbai@moveazy.co.in', 'staff', '{}', '{Mumbai}');
${file("multi_city.sql").match(/create or replace function public\.crm_city_ok[\s\S]*?\n\$\$;/)[0]}
create table public.areas (id uuid primary key default gen_random_uuid(), city text not null default 'Bengaluru', name text not null, chip boolean not null default false,
  sort int not null default 0, parent_id uuid, active boolean not null default true);
insert into public.areas (city, name, chip, sort) values ('Mumbai', 'Powai', true, 30), ('Gurugram', 'Sector 43', false, 140), ('Gurugram', 'Cyber City', true, 10);
create table public.owner_buildings (id uuid primary key default gen_random_uuid(), code text, kind text, owner_id uuid);
create table public.society_accounts (building_id uuid primary key, place_id text not null default '');
create table public.broker_partners (user_id uuid primary key, name text not null default '', phone text not null default '', status text not null default 'approved',
  city text not null default 'Bengaluru', created_at timestamptz default now());
${file("multi_city.sql").match(/create or replace function public\.partner_city[\s\S]*?\n\$\$;/)[0]}
create function public.is_approved_partner() returns boolean language sql stable security definer as $$
  select exists (select 1 from public.broker_partners where user_id = auth.uid() and status = 'approved') $$;
create table public.partner_notifications (id uuid primary key default gen_random_uuid(), broker_id uuid, kind text, title text, body text, link text, created_at timestamptz default now());
create function public.crm_team_emails() returns setof text language sql stable as $$ select 'team@moveazy.co.in'::text $$;
alter table public.crm_clients add column city text not null default 'Bengaluru', add column interests text[] not null default '{}';
alter table public.crm_notifications add column client_id uuid;
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid, type text, body text, created_at timestamptz default now());
create table public.lead_intake (lead_key text primary key, crm_client_id uuid, name text, phone text);
create function public.crm_lead_activate(p_client uuid, p_why text) returns void language sql as $$ select $$;
`);
await db.exec(file("society_prospects.sql"));
await db.exec(file("society_areas.sql"));
await db.exec(file("society_partners.sql"));
await db.exec(file("society_contacts_v2.sql"));

// Before: a Bangalore society that's listed (researched), one that isn't.
await db.exec(`
insert into public.society_prospects (place_id, name, road, lat, lng, amenities) values
  ('osm-way-1000000001', 'Prestige Old', 'koramangala', 12.935, 77.624, '{Pool}'),
  ('osm-way-1000000002', 'Plain Blr', 'btm', 12.916, 77.61, '{}');
insert into public.broker_partners (user_id, name, phone, city) values ('${BLR.uid}', 'Ravi', '9000000001', 'Bengaluru'), ('${MUM.uid}', 'Asha', '9000000002', 'Mumbai');
insert into public.crm_clients (id, user_id, name, phone, city) values ('${U(40)}', '${TENANT.uid}', 'Tina', '9111111111', 'Bengaluru');
`);
await db.exec("update public.broker_partners set society_partner = true; insert into auth.users (id, email) select user_id, 'p' || name || '@x.in' from public.broker_partners;");
await db.exec(file("society_cities.sql"));
await db.exec(file("society_cities.sql")); // re-runnable

console.log("\nCities on societies");
check(await val(db, "select city from public.society_prospects where name = 'Prestige Old'") === "Bengaluru", "existing societies are Bengaluru's");

const imp = await as(db, SUPER, `select public.society_prospects_import('[
  {"place_id":"osm-way-2000000001","name":"Hiranandani Eden","road":"m_powai","city":"Mumbai","area":"Powai","lat":19.118,"lng":72.907},
  {"place_id":"osm-way-2000000002","name":"DLF Park Place","road":"g_s54","city":"gurgaon","area":"Sector 54","lat":28.442,"lng":77.111},
  {"place_id":"osm-way-2000000003","name":"No City Given","road":"btm","area":"BTM","lat":12.91,"lng":77.61}
]'::jsonb)`);
check(!imp.error && one(imp).added === 3, "the super admin imports three", imp.error?.message);
check(await val(db, "select city from public.society_prospects where place_id = 'osm-way-2000000001'") === "Mumbai", "a Mumbai row is filed in Mumbai");
check(await val(db, "select city from public.society_prospects where place_id = 'osm-way-2000000002'") === "Gurugram", "'gurgaon' is Gurugram");
check(await val(db, "select city from public.society_prospects where place_id = 'osm-way-2000000003'") === "Bengaluru", "no city: Bengaluru");
const notSuper = await as(db, ALLSTAFF, `select public.society_prospects_import('[]'::jsonb)`);
check(!!notSuper.error, "only the super admin imports");
await db.exec(`update public.society_prospects set amenities = '{Gym}' where place_id in ('osm-way-2000000001', 'osm-way-2000000002')`);

console.log("\nCRM");
const all = one(await as(db, ALLSTAFF, "select public.society_prospects_list()"));
check(all.length === 5 && all.every((r) => r.city), "staff with every city see all five, each with its city", JSON.stringify(all?.map((r) => r.city)));
const mum = one(await as(db, MUMSTAFF, "select public.society_prospects_list()"));
check(mum.length === 1 && mum[0].name === "Hiranandani Eden", "Mumbai staff see Mumbai's only", JSON.stringify(mum?.map((r) => r.name)));
const sup = one(await as(db, SUPER, "select public.society_prospects_list()"));
check(sup.length === 5, "the super admin sees every city");

console.log("\nPartners");
const nearMum = one(await as(db, MUM, "select public.partner_societies_nearby(19.118, 72.907)"));
check(nearMum.length === 1 && nearMum[0].name === "Hiranandani Eden" && nearMum[0].city === "Mumbai", "a Mumbai partner sees Mumbai's societies only", JSON.stringify(nearMum?.map((r) => r.name)));
const nearBlr = one(await as(db, BLR, "select public.partner_societies_nearby(null, null)"));
check(nearBlr.every((r) => r.city === "Bengaluru") && nearBlr.length === 3, "a Bangalore partner sees Bangalore's", JSON.stringify(nearBlr?.map((r) => r.name)));
const blrId = await val(db, "select id from public.society_prospects where name = 'Prestige Old'");
const cross = await as(db, MUM, `select public.partner_society_start('${blrId}')`);
check(!!cross.error && /in Bengaluru/.test(cross.error.message), "a Mumbai partner can't start a Bangalore society", cross.error?.message);
const mumId = await val(db, "select id from public.society_prospects where place_id = 'osm-way-2000000001'");
const startOk = await as(db, MUM, `select public.partner_society_start('${mumId}')`);
check(!startOk.error, "…but starts a Mumbai one", startOk.error?.message);
const addFar = await as(db, MUM, "select public.partner_society_add('Lodha Bellissimo', 12.93, 77.62, '', 'other')");
check(!!addFar.error && /in Mumbai/.test(addFar.error.message), "a Mumbai partner can't add a society standing in Bangalore", addFar.error?.message);
const addOk = await as(db, MUM, "select public.partner_society_add('Lodha Bellissimo', 18.982, 72.826, 'Mahalaxmi', 'm_tardeo')");
check(!addOk.error, "…and adds one standing in Mumbai", addOk.error?.message);
check(await val(db, "select city || '/' || road from public.society_prospects where name = 'Lodha Bellissimo'") === "Mumbai/m_tardeo", "filed in Mumbai under its area");
const addBlr = await as(db, BLR, "select public.partner_society_add('Sobha Newone', 12.95, 77.7, '', 'other')");
check(!addBlr.error && (await val(db, "select city from public.society_prospects where name = 'Sobha Newone'")) === "Bengaluru", "a Bangalore partner still adds in Bangalore", addBlr.error?.message);

console.log("\nTenants");
const liveAll = one(await as(db, ANON, "select public.societies_live()"));
const liveMum = one(await as(db, ANON, "select public.societies_live(null, null, array['Mumbai'])"));
const liveNcr = one(await as(db, ANON, "select public.societies_live(null, null, array['Gurugram','Noida','Delhi'])"));
const liveBlr = one(await as(db, ANON, "select public.societies_live(19.1, 72.9, array['Bangalore'])"));
check(liveAll.length === 3, "no cities: every listed society", JSON.stringify(liveAll?.map((r) => r.name)));
check(liveMum.length === 1 && liveMum[0].city === "Mumbai", "Mumbai: Mumbai's", JSON.stringify(liveMum?.map((r) => r.name)));
check(liveNcr.length === 1 && liveNcr[0].name === "DLF Park Place", "NCR cities: Gurugram's");
check(liveBlr.length === 1 && liveBlr[0].name === "Prestige Old", "'Bangalore' is Bengaluru");
const old2 = await as(db, ANON, "select public.societies_live(null::numeric, null::numeric)");
check(!old2.error, "the two-argument call still works", old2.error?.message);

const code = await val(db, "select public_code from public.society_prospects where place_id = 'osm-way-2000000001'");
const enq = await as(db, TENANT, `select public.society_enquire('${code}', null)`);
check(!enq.error, "a Bangalore tenant asks for flats in a Mumbai society", enq.error?.message);
check(await val(db, `select city from public.crm_clients where id = '${U(40)}'`) === "Mumbai", "…and is now searching in Mumbai");
const leadsMum = one(await as(db, MUMSTAFF, "select public.crm_society_leads()"));
const leadsAll = one(await as(db, ALLSTAFF, "select public.crm_society_leads()"));
check(leadsMum.length === 1 && leadsMum[0].city === "Mumbai" && leadsAll.length === 1, "Society leads carry the city; Mumbai staff see Mumbai's");

console.log("\nAreas");
check(await val(db, "select count(*) from public.areas where city = 'Mumbai' and name = 'Powai'") === 1, "an area the city had isn't added twice");
check(await val(db, "select count(*) from public.areas where city = 'Mumbai' and name = 'Colaba' and not chip") === 1, "Colaba is added for Mumbai, not as a chip");
check(await val(db, "select count(*) from public.areas where city = 'Gurugram' and name in ('Sector 65', 'Sector 70A', 'Udyog Vihar')") === 3, "Gurugram's sectors are added");
check(await val(db, "select count(*) from public.areas where city = 'Gurugram' and name = 'Sector 43'") === 1, "Sector 43 stays one row");

console.log("\nGrants");
check(!!(await as(db, ANON, "select public.society_prospects_list()")).error, "anon can't read the CRM list");
check(!!(await as(db, ANON, "select public.society_city_box_ok('Mumbai', 19, 72.9)")).error, "helpers aren't callable");

console.log("\nPartners with extra cities (partner_multi_city_societies.sql)");
await db.exec(`alter table public.broker_partners add column if not exists extra_cities text[] not null default '{}';
${file("partner_multi_city.sql").match(/create or replace function public\.partner_cities[\s\S]*?\n\$\$;/)[0]}`);
await db.exec(file("partner_multi_city_societies.sql"));
await db.exec(file("partner_multi_city_societies.sql")); // re-runnable
const mumOnly = one(await as(db, MUM, "select public.partner_societies_nearby(null, null)"));
check(mumOnly.every((r) => r.city === "Mumbai"), "one city: still only theirs", JSON.stringify(mumOnly?.map((r) => r.city)));
const cross2 = await as(db, MUM, `select public.partner_society_start('${blrId}')`);
check(!!cross2.error && /You onboard societies in Mumbai/.test(cross2.error.message), "…and still can't start another city's", cross2.error?.message);
await db.exec(`update public.broker_partners set extra_cities = '{Bengaluru}' where user_id = '${MUM.uid}'`);
const both = one(await as(db, MUM, "select public.partner_societies_nearby(null, null)"));
check(both.some((r) => r.city === "Bengaluru") && both.some((r) => r.city === "Mumbai"), "Mumbai partner given Bengaluru: sees both cities' societies", JSON.stringify(both?.map((r) => r.city)));
const start2 = await as(db, MUM, `select public.partner_society_start('${blrId}')`);
check(!start2.error, "…starts a Bangalore one", start2.error?.message);
const add2 = await as(db, MUM, "select public.partner_society_add('Brigade Twonew', 12.97, 77.71, '', 'other')");
check(!add2.error && (await val(db, "select city from public.society_prospects where name = 'Brigade Twonew'")) === "Bengaluru", "…and adds one standing in Bangalore, filed in Bengaluru", add2.error?.message);
const addG = await as(db, MUM, "select public.partner_society_add('Gurgaon Newone', 28.442, 77.111, '', 'other')");
check(!!addG.error && /in Mumbai or Bengaluru/.test(addG.error.message), "…but not standing in Gurugram", addG.error?.message);

console.log(passed ? "\nALL PASSED" : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
