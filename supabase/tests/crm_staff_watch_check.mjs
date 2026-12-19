/**
 * Apply crm_staff_watch.sql (PGlite) over city_inventory_head.sql and check:
 *   - every staff member's changes, views, shown numbers, calls and openings are
 *     logged, the super admin's and outsiders' are not; nobody else reads them;
 *   - warnings: many opened (hour, day), night, new device / place, opened but
 *     not worked; one per day, each with a notification;
 *   - restrict: the database refuses them at once, they can't be added back by a
 *     side door, their clients stay theirs, and reactivating restores everything;
 *   - the 9:30 summary names everyone; history is brought in once;
 *   - re-running the file is safe.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const read = (f) => readFileSync(new URL(`../${f}`, import.meta.url), "utf8");
const cut = (src, start) => { const at = src.indexOf(start); return src.slice(at, src.indexOf("$$;", at) + 3); };
const CITY_OK = cut(read("multi_city.sql"), "create or replace function public.crm_city_ok");
const SQL = read("city_inventory_head.sql");
const WATCH = read("crm_staff_watch.sql");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};

const SUPER = "yatharth200018@gmail.com";
const HEAD = "head@moveazy.co.in";
const MGR = "mgr@moveazy.co.in";
const HEAD_SCOPES = "{crm.clients.read.priority,crm.clients.write,crm.requirements.write,crm.properties.read,crm.properties.write,crm.properties.verify,crm.visits.write,crm.templates.use,partners.manage}";
const MGR_SCOPES = "{crm.clients.read.all,crm.clients.write,crm.clients.delete,crm.requirements.write,crm.properties.read,crm.properties.write,partners.manage}";
const P1 = "11111111-1111-1111-1111-111111111111";
const P2 = "22222222-2222-2222-2222-222222222222";
const P3 = "33333333-3333-3333-3333-333333333333";

const db = new PGlite();
await db.exec(`
create role anon; create role authenticated;
create schema auth;
grant usage on schema auth to anon, authenticated;
grant usage on schema public to anon, authenticated;
create table auth.users (id uuid primary key, email text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create table public.cities (name text primary key, active boolean default true, sort int default 0);
insert into public.cities (name, sort) values ('Bengaluru', 1), ('Mumbai', 2);
create table public.admin_roles (email text primary key, role text not null default 'crm_manager', scopes text[] not null default '{}',
  notes text default '', created_at timestamptz default now(), cities text[] not null default '{}');
create function public.is_super_admin() returns boolean language sql stable security definer set search_path = public
  as $$ select lower(coalesce(auth.jwt() ->> 'email', '')) = '${SUPER}' $$;
create function public.has_admin_scope(scope text) returns boolean language sql stable security definer set search_path = public
  as $$ select public.is_super_admin() or exists (select 1 from public.admin_roles r where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', '')) and scope = any (r.scopes)) $$;
create function public.is_crm_staff() returns boolean language sql stable security definer set search_path = public
  as $$ select public.is_super_admin() or exists (select 1 from public.admin_roles r where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', '')) and cardinality(r.scopes) > 0) $$;
${CITY_OK}
create table public.crm_clients (id uuid primary key default gen_random_uuid(), name text default '', phone text default '',
  status text default 'fresh', temperature text, note text default '', next_follow_up_at timestamptz, assigned_to text default '',
  tags text[] default '{}', city text not null default 'Bengaluru', user_id uuid);
alter table public.crm_clients enable row level security;
create policy "crm read clients" on public.crm_clients for select to authenticated using (public.has_admin_scope('crm.clients.read.all'));
create policy "crm update clients" on public.crm_clients for update to authenticated
  using (public.has_admin_scope('crm.clients.write') and public.has_admin_scope('crm.clients.read.all')) with check (public.has_admin_scope('crm.clients.write'));
create policy "crm delete clients" on public.crm_clients for delete to authenticated using (public.has_admin_scope('crm.clients.delete'));
create policy "crm city access" on public.crm_clients as restrictive for all to authenticated
  using (not public.is_crm_staff() or public.crm_city_ok(city)) with check (not public.is_crm_staff() or public.crm_city_ok(city));
grant select, insert, update, delete on public.crm_clients to authenticated;
create table public.crm_priority_clients (client_id uuid primary key references public.crm_clients (id) on delete cascade,
  active_from timestamptz not null default now(), added_by text default '', added_at timestamptz default now());
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade,
  actor_email text default '', type text default 'note', body text default '', meta jsonb default '{}', created_at timestamptz default now());
create table public.crm_client_requirements (client_id uuid primary key references public.crm_clients(id) on delete cascade, localities text[] default '{}', budget_max int);
create table public.crm_shortlists (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade,
  property_id text, status text default 'shortlisted', shared_by text default '', shared_at timestamptz, unique (client_id, property_id));
do $$ declare t text; begin
  foreach t in array array['crm_priority_clients','crm_activities','crm_client_requirements','crm_shortlists'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy "staff" on public.%I for all to authenticated using (public.is_crm_staff()) with check (public.is_crm_staff())', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop; end $$;
create table public.inventory (property_id text primary key, city text not null default 'Bengaluru', area text default '', flat_type text default '',
  rent int default 0, deposit int default 0, status text default 'published', images jsonb default '[]', cover_image_url text default '',
  furnishing text default '', poster_name text default '', phone text default '', created_at timestamptz default now());
alter table public.inventory enable row level security;
create policy "read" on public.inventory for select to authenticated using (true);
create policy "crm staff write inventory" on public.inventory for all to authenticated
  using (public.has_admin_scope('crm.properties.write')) with check (public.has_admin_scope('crm.properties.write'));
grant select, insert, update, delete on public.inventory to authenticated;
create table public.broker_partners (user_id uuid primary key references auth.users(id), name text default '', phone text default '',
  alt_phone text default '', agency text default '', status text default 'approved', city text default 'Bengaluru', extra_cities text[] not null default '{}');
create table public.partner_entitlements (id uuid primary key default gen_random_uuid(), user_id uuid, tier text, ends_at timestamptz);
create table public.partner_listings (property_id text primary key, broker_id uuid);
create table public.partner_notifications (id bigint generated always as identity primary key, broker_id uuid, kind text not null
  constraint partner_notifications_kind_check check (kind = any (array['deal','follow_ups'])), title text, body text default '', link text default '',
  created_at timestamptz default now(), read_at timestamptz);
create table public.crm_notifications (id uuid primary key default gen_random_uuid(), for_email text, type text, title text, body text,
  client_id uuid, created_at timestamptz default now());
create table public.follow_up_digests (day date primary key, ran_at timestamptz default now(), crm int default 0, partners int default 0);
create table public.steal_deals (week_start date, property_id text references public.inventory (property_id), sort int default 0, primary key (week_start, property_id));
create table public.day_deals (day date, kind text, property_id text references public.inventory (property_id), primary key (day, kind));
grant select, insert, update, delete on public.steal_deals, public.day_deals to authenticated;
insert into auth.users values ('${P1}', 'p1@x'), ('${P2}', 'p2@x'), ('${P3}', 'p3@x');
insert into public.broker_partners (user_id, name, phone, city, status, extra_cities) values
  ('${P1}', 'Ravi', '9000000001', 'Bengaluru', 'approved', '{}'),
  ('${P2}', 'Sana', '9000000002', 'Mumbai', 'approved', '{Bengaluru}'),
  ('${P3}', 'Old', '9000000003', 'Bengaluru', 'suspended', '{}');
insert into public.admin_roles (email, role, scopes, cities) values
  ('${HEAD}', 'city_inventory_head', '${HEAD_SCOPES}', '{Bengaluru}'),
  ('${MGR}', 'crm_manager', '${MGR_SCOPES}', '{}');
insert into public.crm_clients (id, name, phone, city) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Asha', '9800000001', 'Bengaluru'),
  ('aaaaaaaa-0000-0000-0000-000000000002', 'Bala', '9800000002', 'Bengaluru'),
  ('aaaaaaaa-0000-0000-0000-000000000003', 'Chirag', '9800000003', 'Mumbai');
insert into public.crm_priority_clients (client_id) values ('aaaaaaaa-0000-0000-0000-000000000001'), ('aaaaaaaa-0000-0000-0000-000000000003');
insert into public.crm_priority_clients (client_id, active_from) values ('aaaaaaaa-0000-0000-0000-000000000002', now() + interval '3 days');
insert into public.inventory (property_id, city, area, flat_type, rent) values ('BLR1', 'Bengaluru', 'HSR Layout', '2 BHK', 35000),
  ('MUM1', 'Mumbai', 'Andheri', '1 BHK', 40000);
insert into public.partner_listings values ('BLR1', '${P1}');
`);
await db.exec(SQL);
await db.exec(`create table public.crm_brokers (id uuid primary key default gen_random_uuid(), name text, phone text);
create table public.admin_allowlist (id uuid primary key default gen_random_uuid(), email text unique, added_at timestamptz default now());
create table public.marketing_access (id uuid primary key default gen_random_uuid(), email text, channel_slug text);
create table public.crm_settings (id text primary key, data jsonb);
insert into public.crm_settings values ('main', '{"a": 1}');
grant select, insert, update, delete on public.crm_settings, public.admin_roles, public.admin_allowlist to authenticated;
alter table public.crm_notifications add column actor_email text default '';
insert into public.crm_brokers (name, phone) values ('Kiran', '98000 00077');
update public.inventory set poster_name = 'Owner O', phone = '+919800000088' where property_id = 'MUM1';
insert into public.admin_allowlist (email) values ('${MGR}');
insert into public.marketing_access (email, channel_slug) values ('${MGR}', 'insta'), ('${MGR}', 'yt');
insert into public.admin_roles (email, role, scopes) values ('${SUPER}', 'super_admin', '{admin.roles.write}');
insert into public.crm_activities (client_id, actor_email, type, body, created_at) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'Mgr@moveazy.co.in', 'call', 'old call', now() - interval '2 days'),
  ('aaaaaaaa-0000-0000-0000-000000000001', '${SUPER}', 'call', 'my call', now() - interval '2 days'),
  ('aaaaaaaa-0000-0000-0000-000000000001', 'gone@x', 'call', 'not staff now', now() - interval '2 days');`);
await db.exec(WATCH);
await db.exec(WATCH); // re-run safe
check(true, "the file applies twice");

async function as(who, sql, params) {
  await db.exec(`reset role; select set_config('test.uid', '${who.uid ?? ""}', false), set_config('test.email', '${who.email ?? ""}', false);
    set role ${who.role ?? "authenticated"};`);
  try { return await db.query(sql, params); } finally { await db.exec("reset role"); }
}
const fails = async (who, sql, params) => { try { await as(who, sql, params); return ""; } catch (e) { return e.message; } };
const head = { email: HEAD }, mgr = { email: MGR }, sup = { email: SUPER };
const p1 = { uid: P1, email: "p1@x" }, p2 = { uid: P2, email: "p2@x" };
const log = async (kind) => (await db.query(`select * from public.crm_staff_activity ${kind ? "where kind = $1" : ""} order by id`, kind ? [kind] : [])).rows;

const A = "aaaaaaaa-0000-0000-0000-000000000001", B = "aaaaaaaa-0000-0000-0000-000000000002";
const warns = async (kind) => (await db.query("select * from public.crm_staff_warnings where kind = $1 order by id", [kind])).rows;
const one = async (who, sql, params) => (await as(who, sql, params)).rows[0];
await db.exec("update public.crm_staff_limits set night_from = 0, night_to = 0"); // no hour is night while testing

console.log("\nHistory");
const old = (await db.query("select actor, at < now() - interval '1 day' old, detail from public.crm_staff_activity")).rows;
check(old.length === 1 && old[0].actor === MGR && old[0].old && old[0].detail.body === "old call", "the team's past actions come in once, not yours or an outsider's", JSON.stringify(old));
check((await warns("night")).length === 0, "history raises no warnings");

console.log("\nLogging everyone");
await as(mgr, "update public.crm_clients set temperature = 'hot' where name = 'Bala'");
check((await log("client_updated"))[0]?.actor === MGR, "a manager's change is logged");
await as(sup, "update public.crm_clients set temperature = 'cold' where name = 'Bala'");
check((await log("client_updated")).length === 1, "the super admin's isn't");
await as(mgr, "update public.crm_settings set data = '{\"a\": 2}'");
const st = (await log("record_changed"))[0];
check(st?.detail?.table === "crm_settings" && st.detail.data?.length === 2, "a settings change is logged with before and after", JSON.stringify(st?.detail));
await db.exec("insert into public.crm_clients (id, name, phone) values ('aaaaaaaa-0000-0000-0000-000000000009', 'Temp', '9800000009')");
await as(mgr, "delete from public.crm_clients where name = 'Temp'");
check((await log("record_deleted"))[0]?.label === "Temp", "a deleted client is logged by name");
await as(mgr, "select public.crm_log_view('view_client', 'client', $1, 'Asha')", [A]);
await as(mgr, "select public.crm_log_view('view_client', 'client', $1, 'Asha')", [A]);
check((await log("view_client")).length === 1, "a record opened is logged once per 10 minutes");
await as(p1, "select public.crm_log_view('view_client', 'client', $1, 'x')", [A]);
await as(sup, "select public.crm_log_number('show_number', '9800000001')");
check((await log("show_number")).length === 0 && (await log("view_client")).length === 1, "outsiders and the super admin log nothing");
for (const n of ["+91 98000 00001", "9800000001", "9000000001", "98000-00077", "9800000088", "9777777777"]) await as(mgr, "select public.crm_log_number('show_number', $1, '/crm/clients')", [n]);
const shown = await log("show_number");
check(shown.map((r) => `${r.entity}:${r.label}`).join("|") === "client:Asha|partner:Ravi (partner)|broker:Kiran (broker)|flat:Contact for 1 BHK · Andheri · ₹40,000|number:Another number",
  "a shown number says whose it is", shown.map((r) => `${r.entity}:${r.label}`).join("|"));
check(/permission denied|policy/.test(await fails(mgr, "insert into public.crm_staff_activity (actor, kind) values ('x', 'y')")), "staff can't write the log themselves");
for (const t of ["crm_staff_activity", "crm_staff_warnings", "crm_staff_restricted", "crm_staff_seen_from"])
  check((await one(mgr, `select count(*)::int n from public.${t}`)).n === 0, `staff can't read ${t}`);
check(/Not allowed/.test(await fails(mgr, "select public.crm_staff_summary(current_date, current_date)")), "nor the summary");
check(/Only the super admin/.test(await fails(mgr, `select public.crm_staff_restrict('${HEAD}')`)), "nor restrict anybody");
check(/permission denied/.test(await fails({ role: "anon" }, "select public.crm_my_access()")), "signed-out visitors can call none of it");

console.log("\nDevices and places");
const open = (d, a, p) => as(mgr, "select public.crm_staff_session($1, $2, $3)", [d, a, p]);
await open("d1", "Chrome on Windows", "Bengaluru");
check((await warns("new_device")).length + (await warns("new_place")).length === 0 && (await log("crm_open")).length === 1, "the first device and place are just noted");
await open("d1", "Chrome on Windows", "Bengaluru");
check((await log("crm_open")).length === 1, "opening again soon isn't a new line");
await open("d2", "Chrome on Android", "Pune");
check(/Android/.test((await warns("new_device"))[0]?.title ?? "") && /Pune/.test((await warns("new_place"))[0]?.title ?? ""), "a new device and a new place each warn");
await open("d3", "x", "Pune");
check((await warns("new_device")).length === 1, "one warning of a kind per day");

console.log("\nToo many opened");
await db.exec("update public.crm_staff_limits set per_hour = 5, per_day = 8");
check((await warns("many_hour")).length === 0, "nothing yet");
await db.exec("insert into public.crm_clients (name, phone) select 'C' || g, '98111000' || lpad(g::text, 2, '0') from generate_series(1, 30) g");
const ids = (await db.query("select id, name from public.crm_clients where name like 'C%' and name <> 'Chirag' order by name")).rows;
for (const r of ids.slice(0, 2)) await as(head, "select public.crm_log_view('view_client', 'client', $1, $2)", [r.id, r.name]);
check((await warns("many_hour")).length === 0, "two opened: fine");
for (const r of ids.slice(2, 12)) await as(head, "select public.crm_log_view('view_client', 'client', $1, $2)", [r.id, r.name]);
check((await warns("many_hour")).map((w) => w.actor).join() === HEAD && (await warns("many_day")).length === 1, "past the limits: one warning for the hour, one for the day");
const notes = (await db.query("select title, for_email from public.crm_notifications where type = 'staff_warning'")).rows;
check(notes.length === 4 && notes.every((n) => n.for_email === SUPER) && notes.some((n) => /Check head: opened 5 records/.test(n.title)), "each warning is a notification for you", JSON.stringify(notes));

console.log("\nLate night");
await db.exec(`update public.crm_staff_limits set night_from = extract(hour from now() at time zone 'Asia/Kolkata')::int,
  night_to = (extract(hour from now() at time zone 'Asia/Kolkata')::int + 1) % 24`);
await as(mgr, "select public.crm_log_view('view_page', 'page', '/crm/visits', 'Visits')");
await as(mgr, "select public.crm_log_view('view_page', 'page', '/crm/clients', 'Clients')");
check((await warns("night")).length === 1, "use at night warns once a night");
await db.exec("update public.crm_staff_limits set night_from = 0, night_to = 0");

console.log("\nThe panel");
const sum = (await one(sup, "select public.crm_staff_summary((now() at time zone 'Asia/Kolkata')::date, (now() at time zone 'Asia/Kolkata')::date) s")).s;
const of = (e) => sum.people.find((p) => p.email === e);
check(sum.people.length === 2 && !of(SUPER), "lists the team, not you", JSON.stringify(sum.people.map((p) => p.email)));
check(of(HEAD).opened === 12 && of(HEAD).looked === 12 && of(HEAD).worked === 0 && of(MGR).numbers === 5, "counts per person", JSON.stringify(of(HEAD)));
check(of(MGR).warnings === 3 && sum.warnings.length === 5, "and warnings not looked at yet", JSON.stringify(sum.warnings.map((w) => w.kind)));
await as(sup, "select public.crm_staff_warning_seen($1)", [sum.warnings[0].id]);
check((await one(sup, "select public.crm_staff_summary(current_date, current_date) s")).s.warnings.length === 4, "marking one as seen removes it");
await as(sup, "select public.crm_staff_limits_save(60, 120)");
check(/from 5 up/.test(await fails(sup, "select public.crm_staff_limits_save(1, 120)")) && /Not allowed/.test(await fails(mgr, "select public.crm_staff_limits_save(60, 120)")), "only you change the limits, sensibly");

console.log("\nRestrict");
await db.exec(`update public.crm_clients set assigned_to = '${MGR}' where id = '${B}'`);
const before = (await db.query("select to_jsonb(r) j from public.admin_roles r where email = $1", [MGR])).rows[0].j;
check((await one(mgr, "select public.crm_my_access() a")).a === "ok", "they're in");
await as(sup, "select public.crm_staff_restrict($1, 'Left the team')", [MGR.toUpperCase()]);
check((await one(mgr, "select public.crm_my_access() a")).a === "restricted", "then told they're restricted");
check((await one(mgr, "select count(*)::int n from public.crm_clients")).n === 0, "no client is readable");
check((await one(mgr, "select public.is_crm_staff() s")).s === false, "nor anything for staff");
await as(mgr, "update public.crm_clients set note = 'x'");
check((await db.query("select count(*)::int n from public.crm_clients where note = 'x'")).rows[0].n === 0, "nor changeable");
for (const t of ["admin_allowlist", "marketing_access"]) check((await db.query(`select count(*)::int n from public.${t}`)).rows[0].n === 0, `${t} access goes too`);
check(/restricted/.test(await fails({ email: SUPER }, `insert into public.admin_roles (email, role) values ('${MGR}', 'crm_manager')`)), "they can't be added back on the Team page");
check(/restricted/.test(await fails({ email: HEAD }, `insert into public.admin_allowlist (email) values ('${MGR}')`)), "nor by somebody else");
check((await db.query("select assigned_to a from public.crm_clients where id = $1", [B])).rows[0].a === MGR, "their clients stay theirs");
const s2 = (await one(sup, "select public.crm_staff_summary(current_date, current_date) s")).s.people.find((p) => p.email === MGR);
check(s2.restricted_at && s2.reason === "Left the team" && s2.role === "crm_manager", "the panel shows them restricted, with the reason");
check(/yourself/.test(await fails(sup, "select public.crm_staff_restrict($1)", [SUPER])) && /isn't on the team/.test(await fails(sup, "select public.crm_staff_restrict('nobody@x')")), "not you, not a stranger");
await as(sup, "select public.crm_staff_restrict($1)", [MGR]);
await db.exec(WATCH);
check((await one(mgr, "select public.crm_my_access() a")).a === "restricted", "re-running the file keeps them restricted");
await as(sup, "select public.crm_staff_reactivate($1)", [MGR]);
const after = (await db.query("select to_jsonb(r) j from public.admin_roles r where email = $1", [MGR])).rows[0].j;
check(JSON.stringify(after) === JSON.stringify(before), "reactivating restores the role, scopes and cities exactly");
check((await one(mgr, "select count(*)::int n from public.crm_clients")).n === 33, "and they see clients again");
check((await db.query("select count(*)::int n from public.marketing_access")).rows[0].n === 2 && (await db.query("select count(*)::int n from public.admin_allowlist")).rows[0].n === 1, "with the rest of their access");
check((await log("access_restricted")).length === 1 && (await log("access_restored")).length === 1, "both are in the log");

console.log("\nThe 9:30 summary");
await db.exec(`insert into public.crm_staff_activity (actor, kind, entity, entity_id, at) select '${HEAD}', 'view_client', 'client', 'k' || g, now() - interval '1 day' from generate_series(1, 25) g;
insert into public.crm_staff_activity (actor, kind, entity, entity_id, at) values ('${HEAD}', 'flat_shared', 'client', 'k1', now() - interval '1 day')`);
await db.exec("insert into public.follow_up_digests (day) values (current_date)");
check(/looked at 25 clients yesterday and worked on only 1/.test((await warns("no_work"))[0]?.title ?? ""), "opened many, worked on few: a warning");
const dg = (await db.query("select body from public.crm_notifications where type = 'staff_activity'")).rows;
check(dg.length === 1 && /head: 25 records opened · 0 numbers shown · 0 calls · 0 WhatsApps · 1 flats shared/.test(dg[0].body) && /WARNING: looked at 25/.test(dg[0].body) && /mgr: 0 records/.test(dg[0].body),
  "the summary names everyone, with warnings", dg[0]?.body);

console.log(passed ? "\nAll checks passed.\n" : "\nSOME CHECKS FAILED.\n");
process.exit(passed ? 0 : 1);
