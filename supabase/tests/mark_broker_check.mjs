/**
 * Apply crm_phone_leads.sql, crm_partners_not_leads.sql and crm_mark_broker.sql
 * (PGlite) over a stand-in CRM and check marking a lead Broker:
 *   - a lead with an account becomes an approved partner at once, in the city
 *     picked, with no Premium; its untouched sign-up lead is kept;
 *   - a lead with no account is held, and joins approved (in that city) the
 *     moment the number signs up;
 *   - a number that is already a partner (own or second number) changes nothing;
 *   - the Brokers directory gets the number once;
 *   - crm_broker_phones lists partners (both numbers), the directory and marks;
 *   - only staff who edit clients may mark or undo; tenants may not read numbers;
 *   - undo removes a partner the mark made only while unused, and the directory
 *     row only while no flat names it; it is logged; re-running the file is safe.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED TO APPLY: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const read = (f) => readFileSync(new URL(`../${f}`, import.meta.url), "utf8");
const cut = (src, start) => { const at = src.indexOf(start); return src.slice(at, src.indexOf("$$;", at) + 3); };
const NORMALIZE = cut(read("lead_intake.sql"), "create or replace function public.normalize_mobile");
const CITY = cut(read("multi_city.sql"), "create or replace function public.normalize_city");
const SQL = read("crm_mark_broker.sql");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};

const db = new PGlite();
await db.exec(`
create role anon; create role authenticated;
create schema auth;
grant usage on schema auth to anon, authenticated;
create table auth.users (id uuid primary key, email text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create function public.is_crm_staff() returns boolean language sql stable as $$ select coalesce(current_setting('test.staff', true), '') = 'on' $$;
create function public.has_admin_scope(s text) returns boolean language sql stable
  as $$ select s = any(string_to_array(coalesce(current_setting('test.scopes', true), ''), ',')) $$;
${NORMALIZE}
${CITY}
create table public.user_profiles (id uuid primary key, name text default '', email text default '', phone text default '',
  role text default 'customer', created_at timestamptz default now(), updated_at timestamptz default now());
create table public.crm_clients (id uuid primary key default gen_random_uuid(), user_id uuid unique, name text default '', phone text default '',
  email text default '', source text default 'app', status text default 'fresh', city text not null default 'Bengaluru',
  created_at timestamptz default now(), updated_at timestamptz default now());
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade,
  actor_email text default '', type text default 'note', body text default '', meta jsonb default '{}', created_at timestamptz default now());
create table public.crm_client_requirements (client_id uuid primary key references public.crm_clients(id) on delete cascade, localities text[] default '{}');
create table public.crm_shortlists (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade, property_id text);
create table public.partner_lead_assignments (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade, broker_id uuid);
create table public.broker_partners (user_id uuid primary key references auth.users(id) on delete cascade, name text not null default '',
  phone text not null default '', alt_phone text not null default '', email text not null default '', agency text not null default '',
  status text not null default 'pending' check (status in ('pending', 'approved', 'suspended')), approved_at timestamptz,
  approved_by text not null default '', city text not null default 'Bengaluru', profile_completed_at timestamptz,
  created_at timestamptz default now(), updated_at timestamptz default now());
create table public.partner_entitlements (id uuid primary key default gen_random_uuid(), user_id uuid, tier text, ends_at timestamptz);
create table public.user_requirements (user_id uuid primary key, localities text[] default '{}', flat_types text[] default '{}',
  budget_min numeric, budget_max numeric, email text default '');
create table public.crm_brokers (id uuid primary key default gen_random_uuid(), name text not null, phone text not null default '',
  agency text not null default '', email text not null default '', notes text not null default '', created_by text not null default '',
  created_at timestamptz not null default now());
create table public.inventory_private (property_id text primary key, broker_id uuid references public.crm_brokers(id) on delete set null);
create table public.user_sessions (id uuid primary key default gen_random_uuid(), user_id uuid, app text not null default '', started_at timestamptz default now());
create table public.app_events (id bigint generated always as identity primary key, app text, user_id uuid, at timestamptz default now());
create table public.partner_listings (property_id text primary key, broker_id uuid);
`);
await db.exec(read("crm_phone_leads.sql"));
await db.exec(read("crm_partners_not_leads.sql"));
await db.exec(SQL);

async function as(who, sql) {
  await db.exec(`reset role; select set_config('test.uid', '${who.uid ?? ""}', false), set_config('test.email', '${who.email ?? ""}', false),
    set_config('test.staff', '${who.staff ? "on" : ""}', false), set_config('test.scopes', '${who.scopes ?? ""}', false);
    set role ${who.role ?? "authenticated"};`);
  try { return { rows: (await db.query(sql)).rows, error: null }; } catch (e) { return { rows: null, error: e }; } finally { await db.exec("reset role"); }
}
const q = async (sql) => (await db.query(sql)).rows;
const val = async (sql) => Object.values((await q(sql))[0] ?? {})[0];

const U = (n) => `f0000000-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const L = (n) => `c0000000-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const STAFF = { uid: U(90), email: "agent@moveazy.co.in", staff: true, scopes: "crm.clients.write" };
const VIEWER = { uid: U(91), email: "viewer@moveazy.co.in", staff: true, scopes: "crm.clients.read.all" };
const TENANT = { uid: U(92), email: "t@x.in" };
const mark = (who, lead, city) => as(who, `select public.crm_mark_broker('${lead}', ${city == null ? "null" : `'${city}'`}) as r`);
const unmark = (who, lead) => as(who, `select public.crm_unmark_broker('${lead}') as r`);
const res = (r) => r.rows?.[0]?.r;

// Leads:
//  1 Ankit   — signed up on the site (account U1, number on profile), untouched Fresh sign-up lead
//  2 Bhavesh — phone-only lead, no account
//  3 Chetan  — lead whose number is a pending partner's SECOND number
//  4 Dev     — no number
//  5 Esha    — number already in the Brokers directory, no account
//  6 Farhan  — no account; marked, then a flat names his directory row
await db.exec(`
insert into auth.users values ('${U(1)}', 'ankit@gmail.com'), ('${U(3)}', 'chetan@gmail.com');
insert into public.broker_partners (user_id, name, phone, alt_phone, status) values ('${U(3)}', 'Chetan', '9811111111', '+91 98000 00003', 'pending');
insert into public.crm_clients (id, user_id, name, phone, email, source, status) values
  ('${L(1)}', '${U(1)}', 'Ankit', '9800000001', 'ankit@gmail.com', 'signup', 'fresh'),
  ('${L(2)}', null, 'Bhavesh', '98000 00002', '', 'phone', 'fresh'),
  ('${L(3)}', null, 'Chetan', '9800000003', '', 'phone', 'fresh'),
  ('${L(4)}', null, 'Dev', '', '', 'manual', 'fresh'),
  ('${L(5)}', null, 'Esha', '9800000005', '', 'manual', 'fresh'),
  ('${L(6)}', null, 'Farhan', '9800000006', '', 'manual', 'fresh')
  on conflict do nothing;
insert into public.crm_brokers (name, phone) values ('Esha Realty', '+919800000005');
insert into public.user_profiles (id, name, email, phone) values ('${U(1)}', 'Ankit', 'ankit@gmail.com', '9800000001');
`);
check(await val(`select count(*)::int from public.crm_clients`) === 6, "six leads to start with");

console.log("\nwho may");
let r = await mark(VIEWER, L(2), "Pune");
check(r.error?.code === "42501", "staff without client edit can't mark", r.error?.message);
r = await mark(TENANT, L(2), "Pune");
check(r.error?.code === "42501", "a tenant can't mark", r.error?.message);
r = await as(TENANT, "select * from public.crm_broker_phones()");
check(r.error?.code === "42501", "a tenant can't read broker numbers", r.error?.message);
r = await as({ role: "anon" }, `select public.crm_mark_broker('${L(2)}', 'Pune')`);
check(/permission denied/.test(r.error?.message ?? ""), "anon can't even call it", r.error?.message);
r = await mark(STAFF, L(4), "Pune");
check(r.error?.code === "22023", "a lead with no number can't be marked", r.error?.message);
r = await mark(STAFF, L(2), "Atlantis");
check(r.error?.code === "22023", "an unknown city is refused", r.error?.message);

console.log("\nlead with an account → partner now");
r = await mark(STAFF, L(1), "mumbai");
check(res(r)?.state === "partner" && res(r)?.already === false, "Ankit is a partner at once", JSON.stringify(r.error?.message ?? res(r)));
let bp = (await q(`select * from public.broker_partners where user_id = '${U(1)}'`))[0];
check(bp?.status === "approved", "approved", bp?.status);
check(bp?.city === "Mumbai", "in the city picked", bp?.city);
check(bp?.phone === "9800000001" && bp?.email === "ankit@gmail.com" && bp?.name === "Ankit", "name, number and email from the lead",
  JSON.stringify(bp));
check(/^crm mark · agent@moveazy\.co\.in$/.test(bp?.approved_by ?? ""), "approved by the mark, with who", bp?.approved_by);
check(await val(`select count(*)::int from public.partner_entitlements`) === 0, "no Premium given");
check(await val(`select count(*)::int from public.crm_clients where id = '${L(1)}'`) === 1,
  "the untouched sign-up lead is kept (partners-not-leads tidy-up skips it)");
let m = (await q(`select * from public.crm_broker_marks where phone = '9800000001'`))[0];
check(m?.made_partner === true && m?.user_id === U(1) && m?.joined_at != null && m?.client_id === L(1), "the mark knows it made the partner",
  JSON.stringify(m));
check(await val(`select count(*)::int from public.crm_brokers where phone = '9800000001'`) === 1, "added to the Brokers directory");
check(await val(`select count(*)::int from public.crm_activities where client_id = '${L(1)}' and body = 'Marked as broker · Mumbai' and actor_email = 'agent@moveazy.co.in'`) === 1,
  "logged on the lead with who");

console.log("\nlead with no account → held, joins on sign-up");
r = await mark(STAFF, L(2), "Pune");
check(res(r)?.state === "waiting", "Bhavesh is held", JSON.stringify(r.error?.message ?? res(r)));
check(await val(`select count(*)::int from public.broker_partners where phone like '%9800000002'`) === 0, "no partner yet");
r = await mark(STAFF, L(2), "Pune");
check(res(r)?.state === "waiting" && res(r)?.already === true, "marking again changes nothing", JSON.stringify(res(r)));
check(await val(`select count(*)::int from public.crm_brokers where phone = '9800000002'`) === 1, "directory row once");
// He signs in with Google and the partner app registers him (partner_register's insert).
await db.exec(`insert into auth.users values ('${U(2)}', 'bhavesh@gmail.com');
  insert into public.broker_partners (user_id, name, phone, email, status, city) values ('${U(2)}', 'Bhavesh B', '+91 98000 00002', 'bhavesh@gmail.com', 'pending', 'Bengaluru');`);
bp = (await q(`select * from public.broker_partners where user_id = '${U(2)}'`))[0];
check(bp?.status === "approved" && bp?.approved_at != null, "joins approved", bp?.status);
check(bp?.city === "Pune", "in the city the team picked", bp?.city);
m = (await q(`select * from public.crm_broker_marks where phone = '9800000002'`))[0];
check(m?.user_id === U(2) && m?.joined_at != null && m?.made_partner === false, "the mark records the join", JSON.stringify(m));
check(await val(`select count(*)::int from public.partner_entitlements`) === 0, "still no Premium");
// A stranger signing up is untouched.
await db.exec(`insert into auth.users values ('${U(7)}', 's@gmail.com');
  insert into public.broker_partners (user_id, phone, status) values ('${U(7)}', '9899999999', 'pending');`);
check(await val(`select status from public.broker_partners where user_id = '${U(7)}'`) === "pending", "an unmarked sign-up is left to the normal rules");

console.log("\nalready a partner → nothing changes");
r = await mark(STAFF, L(3), "Delhi");
check(res(r)?.state === "partner" && res(r)?.already === true, "second-number partner: already a partner", JSON.stringify(res(r)));
check(await val(`select status from public.broker_partners where user_id = '${U(3)}'`) === "pending", "pending stays pending");
check(await val(`select city from public.broker_partners where user_id = '${U(3)}'`) === "Bengaluru", "city unchanged");
check(await val(`select count(*)::int from public.crm_broker_marks where phone = '9800000003'`) === 0, "no mark made");

console.log("\nalready in the directory");
r = await mark(STAFF, L(5), "Bengaluru");
check(res(r)?.state === "waiting" && res(r)?.directory === false, "held, directory not added again", JSON.stringify(res(r)));
check(await val(`select count(*)::int from public.crm_brokers where public.normalize_mobile(phone) = '9800000005'`) === 1, "one directory row");

console.log("\nthe broker numbers");
const phones = new Map((await as(STAFF, "select * from public.crm_broker_phones()")).rows.map((x) => [x.phone, x]));
check(phones.get("9800000001")?.partner_status === "approved" && phones.get("9800000001")?.marked && phones.get("9800000001")?.in_directory,
  "Ankit: partner, marked, in directory", JSON.stringify(phones.get("9800000001")));
check(phones.get("9800000003")?.partner_status === "pending" && !phones.get("9800000003")?.marked, "Chetan's second number shows pending partner");
check(phones.get("9811111111")?.partner_status === "pending", "Chetan's own number too");
check(phones.get("9800000005")?.in_directory && phones.get("9800000005")?.partner_status == null && phones.get("9800000005")?.marked_city === "Bengaluru",
  "Esha: directory + waiting", JSON.stringify(phones.get("9800000005")));
check(!phones.has("") && !phones.has("9800000004"), "no blanks, no ordinary leads");
check((await as(VIEWER, "select count(*)::int n from public.crm_broker_phones()")).rows?.[0]?.n === phones.size, "any staff may read them");

console.log("\nundo");
r = await unmark(VIEWER, L(1));
check(r.error?.code === "42501", "staff without client edit can't undo");
r = await unmark(STAFF, L(1));
check(res(r)?.partner_removed === true && res(r)?.directory_removed === true, "unused partner and the added directory row go", JSON.stringify(r.error?.message ?? res(r)));
check(await val(`select count(*)::int from public.broker_partners where user_id = '${U(1)}'`) === 0, "Ankit is no longer a partner");
check(await val(`select count(*)::int from public.crm_broker_marks where phone = '9800000001'`) === 0, "mark gone");
check(await val(`select count(*)::int from public.crm_clients where id = '${L(1)}'`) === 1, "the lead stays");
check(await val(`select count(*)::int from public.crm_activities where client_id = '${L(1)}' and body like 'Broker mark undone%'`) === 1, "undo logged");
r = await unmark(STAFF, L(1));
check(r.error?.code === "P0002", "undo twice: not marked", r.error?.message);

r = await mark(STAFF, L(1), "Mumbai");
check(res(r)?.state === "partner", "marked again: partner again");
await db.exec(`insert into public.user_sessions (user_id, app) values ('${U(1)}', 'partner')`);
r = await unmark(STAFF, L(1));
check(res(r)?.partner_removed === false && res(r)?.stays_partner === true, "used the app: stays a partner", JSON.stringify(res(r)));
check(await val(`select count(*)::int from public.broker_partners where user_id = '${U(1)}'`) === 1, "still a partner");

r = await unmark(STAFF, L(2));
check(res(r)?.stays_partner === true && res(r)?.partner_removed === false, "joined by himself: stays a partner", JSON.stringify(res(r)));
check(await val(`select count(*)::int from public.broker_partners where user_id = '${U(2)}'`) === 1, "Bhavesh still a partner");

r = await unmark(STAFF, L(5));
check(res(r)?.directory_removed === false, "a directory row the mark didn't add stays", JSON.stringify(res(r)));
check(await val(`select count(*)::int from public.crm_brokers where public.normalize_mobile(phone) = '9800000005'`) === 1, "Esha still in directory");

r = await mark(STAFF, L(6), "Hyderabad");
await db.exec(`insert into public.inventory_private values ('MZ-F1', (select directory_id from public.crm_broker_marks where phone = '9800000006'))`);
r = await unmark(STAFF, L(6));
check(res(r)?.directory_removed === false, "a directory row a flat names stays", JSON.stringify(res(r)));
check(await val(`select count(*)::int from public.crm_brokers where phone = '9800000006'`) === 1, "Farhan still in directory");

r = await unmark(STAFF, L(3));
check(r.error?.code === "P0002", "undo on an auto-detected (never marked) broker: refused", r.error?.message);

console.log("\nre-run");
await db.exec(SQL);
check(await val(`select count(*)::int from public.broker_partners`) === 4, "re-running the file keeps everything");

console.log(passed ? "\nALL PASSED" : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
