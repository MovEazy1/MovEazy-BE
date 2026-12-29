/**
 * Apply society_site_request.sql (PGlite) over the real society, lead intake
 * and enquiry functions, and check a request from the gated societies site:
 * one client, one Society lead, alerts, what they picked, nothing overwritten.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

const file = (n) => readFileSync(new URL(`../${n}`, import.meta.url), "utf8").replace(/create extension if not exists "pgcrypto";/g, "");
const PRELUDE = readFileSync(new URL("./owner_check.mjs", import.meta.url), "utf8").split("const PRELUDE = `")[1].split("`;")[0];
const fn = (f, name) => file(f).match(new RegExp(`create or replace function public\\.${name}\\([\\s\\S]*?\\n\\$\\$;`))[0];
let passed = true;
const check = (ok, why, extra = "") => { console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok ? "" : ` — ${extra}`}`); if (!ok) passed = false; };

const db = new PGlite();
const step = async (what, sql) => { try { await db.exec(sql); } catch (e) { console.error(`FAILED at ${what}: ${e.message}`); process.exit(1); } };
await step("prelude", PRELUDE);
const has = async (sql) => (await db.query(`select (${sql}) v`)).rows[0].v;
if (!(await has("to_regprocedure('public.normalize_mobile(text)') is not null"))) await step("normalize", fn("lead_intake.sql", "normalize_mobile"));
await step("stubs", `
create table if not exists public.broker_partners (user_id uuid primary key, name text not null default '', phone text not null default '', status text not null default 'approved', city text not null default 'Bengaluru', created_at timestamptz default now());
create table public.owner_buildings (id uuid primary key default gen_random_uuid(), code text, kind text, owner_id uuid);
create table public.society_accounts (building_id uuid primary key, place_id text not null default '');
create function public.is_approved_partner() returns boolean language sql stable as $$ select false $$;
create table public.partner_notifications (id uuid primary key default gen_random_uuid(), broker_id uuid, kind text, title text, body text, link text, created_at timestamptz default now());
create function public.crm_team_emails() returns setof text language sql stable as $$ select 'team@x'::text union all select 'two@x' $$;
create function public.crm_city_ok(p text) returns boolean language sql stable as $$ select true $$;
alter table public.crm_clients add column if not exists city text not null default 'Bengaluru', add column if not exists note text default '',
  add column if not exists source text default 'app', add column if not exists status text default 'fresh', add column if not exists updated_at timestamptz default now(),
  add column if not exists created_at timestamptz default now();
alter table public.crm_clients alter column id set default gen_random_uuid();
alter table public.crm_notifications add column if not exists client_id uuid;
create table if not exists public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid, type text, body text, created_at timestamptz default now());
create table if not exists public.user_requirements (user_id uuid primary key);
drop table if exists public.crm_client_requirements cascade;
${file("crm_schema.sql").match(/create table if not exists public\.crm_client_requirements \([\s\S]*?\n\);/)[0]}
${file("lead_intake.sql").match(/create table if not exists public\.lead_intake \([\s\S]*?\n\);/)[0]}
alter table public.lead_intake add column if not exists lead_type text default 'questionnaire', add column if not exists property_id text default '';
alter table public.crm_clients add column if not exists lead_type text not null default 'active', add column if not exists lead_type_at timestamptz,
  add column if not exists lead_type_by text not null default '', add column if not exists interests text[] not null default '{}';
${fn("lead_intake_direct.sql", "save_lead_intake")}
${fn("lead_types.sql", "crm_clients_lead_type_new")}
create trigger t1 before insert on public.crm_clients for each row execute function public.crm_clients_lead_type_new();
${fn("lead_types.sql", "crm_lead_activate")}
`);
for (const f of ["society_prospects.sql", "society_areas.sql", "society_partners.sql", "society_contacts_v2.sql"]) await step(f, file(f));
await step("city", "alter table public.society_prospects add column if not exists city text not null default 'Bengaluru';");
await step("society_public.sql", file("society_public.sql"));
await step("society_site_request.sql", file("society_site_request.sql"));
await step("again", file("society_site_request.sql"));
await step("rows", `
insert into public.society_prospects (place_id, name, road, lat, lng, amenities) values
  ('osm-way-1', 'SJR Blue Waters', 'btm', 12.9, 77.68, '{Pool}'), ('osm-way-2', 'Sobha Eternia', 'btm', 12.9, 77.67, '{Pool}');
insert into public.crm_clients (name, phone, note) values ('Known Person', '9811111111', 'team note');
insert into public.crm_client_requirements (client_id, flat_types, updated_by) select id, '{3 BHK}', 'agent@x' from public.crm_clients where phone = '9811111111';
do $$ begin if not exists (select 1 from auth.users where id = 'a0000000-0000-0000-0000-000000000001') then insert into auth.users (id) values ('a0000000-0000-0000-0000-000000000001'); end if; end $$;
insert into public.crm_clients (user_id, name, phone) values ('a0000000-0000-0000-0000-000000000001', 'Own Answers', '9822222222');
insert into public.user_requirements (user_id) values ('a0000000-0000-0000-0000-000000000001');`);

const q = async (sql, p) => (await db.query(sql, p)).rows;
const code = async (n) => (await q("select public_code c from public.society_prospects where name = $1", [n]))[0].c;
const A = await code("SJR Blue Waters"), B = await code("Sobha Eternia");
async function ask(o = {}) {
  const r = { code: A, name: "Riya", phone: "+91 98765 43210", bhk: "2 BHK", min: 40000, max: 60000, move: "Within 15 days", ...o };
  await db.exec("set role anon");
  try { await db.query("select public.society_site_request($1,$2,$3,$4,$5,$6,$7)", [r.code, r.name, r.phone, r.bhk, r.min, r.max, r.move]); return ""; }
  catch (e) { return e.message; } finally { await db.exec("reset role"); }
}

let e = await ask();
check(e === "", "a visitor with no account can send a request", e);
let c = (await q("select * from public.crm_clients where phone = '9876543210'"));
check(c.length === 1 && c[0].name === "Riya" && c[0].source === "gated_societies" && c[0].lead_type === "active" && c[0].city === "Bengaluru",
  "it becomes one Active client in the normal leads", JSON.stringify(c));
let l = await q("select * from public.society_leads where phone = '9876543210'");
check(l.length === 1 && l[0].client_id === c[0].id && l[0].stage === "new", "and one Society lead, tied to that client", JSON.stringify(l));
let ev = (await q("select body from public.society_lead_events order by id")).map((r) => r.body);
check(ev.includes("2 BHK · ₹40K–60K · move in: within 15 days"), "the Society lead says what they picked", ev.join("|"));
let rq = (await q("select * from public.crm_client_requirements where client_id = $1", [c[0].id]))[0];
check(rq?.flat_types[0] === "2 BHK" && +rq.budget_min === 40000 && +rq.budget_max === 60000 && rq.move_in === "Within 15 days", "the requirement card is filled", JSON.stringify(rq));
check((await q("select * from public.crm_notifications where client_id = $1", [c[0].id])).length === 2, "each team member gets one alert");

await ask();
check((await q("select 1 from public.society_leads")).length === 1 && (await q("select 1 from public.crm_notifications")).length === 2
  && (await q("select 1 from public.lead_intake")).length === 1 && (await q("select 1 from public.crm_clients where phone = '9876543210'")).length === 1
  && (await q("select 1 from public.society_lead_events")).length === 2, "sending the same thing twice adds nothing");
await ask({ code: B, bhk: "3 BHK", min: 100000, max: null, move: "Flexible" });
check((await q("select 1 from public.society_leads where phone = '9876543210'")).length === 2, "another society is another Society lead for the same client");
ev = (await q("select body from public.society_lead_events order by id")).map((r) => r.body);
check(ev.includes("3 BHK · above ₹100K · move in: flexible"), "an open-ended budget reads right", ev.join("|"));
check((await q("select flat_types from public.crm_client_requirements where client_id = $1", [c[0].id]))[0].flat_types[0] === "2 BHK", "the first requirement stays");

await ask({ phone: "9811111111", name: "Someone Else", min: 0, max: 40000 });
c = await q("select c.*, r.flat_types, r.updated_by from public.crm_clients c join public.crm_client_requirements r on r.client_id = c.id where phone = '9811111111'");
check(c.length === 1 && c[0].name === "Known Person" && c[0].note === "team note" && c[0].flat_types[0] === "3 BHK" && c[0].updated_by === "agent@x",
  "a client the team knows keeps their name, note and requirement", JSON.stringify(c));
await ask({ phone: "9822222222" });
check((await q("select 1 from public.crm_client_requirements r join public.crm_clients c on c.id = r.client_id where c.phone = '9822222222'")).length === 0
  && (await q("select 1 from public.society_leads where phone = '9822222222'")).length === 1, "a client with their own saved answers keeps them, and is still a lead");

const n = async () => (await q("select count(*)::int n from public.society_leads"))[0].n, before = await n();
for (const [bad, re, why] of [[{ phone: "12345" }, /10-digit/, "a bad number"], [{ name: "  " }, /name/, "no name"], [{ bhk: "<b>" }, /size/, "a made-up size"],
  [{ min: 90000, max: 10 }, /budget/, "a wrong budget"], [{ move: "x" }, /move in/, "a made-up move-in"], [{ code: "NOPE99" }, /listed/, "an unknown society"]]) {
  e = await ask(bad); check(re.test(e), `${why} is refused`, e);
}
check((await n()) === before, "and saves nothing");
await db.exec("set role anon"); e = await db.query("select * from public.society_leads").then(() => "", (x) => x.message); await db.exec("reset role");
check(/denied/.test(e), "visitors can't read the leads", e);
await db.exec(`insert into public.society_leads (prospect_id, phone) select id, '9833333333' from public.society_prospects, generate_series(1, 5) where public_code is not null`);
const nn = await q("select count(*)::int n from public.crm_notifications"); e = await ask({ phone: "9833333333" });
check(e === "" && (await q("select count(*)::int n from public.crm_notifications"))[0].n === nn[0].n, "the 11th request of a day from one number alerts nobody", e);
console.log(passed ? "\nPASS" : "\nFAILED"); process.exit(passed ? 0 : 1);
