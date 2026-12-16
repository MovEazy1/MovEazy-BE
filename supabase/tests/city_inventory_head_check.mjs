/**
 * Apply city_inventory_head.sql (PGlite) over a stand-in CRM and check:
 *   - a head reads and changes only Priority clients, in their cities; never deletes one;
 *   - a head adds/edits flats only in their cities and never deletes a flat;
 *   - heads are off the team list (round robin, summaries);
 *   - every change a head makes lands in crm_staff_activity (with what changed);
 *     a manager's changes do not; views are logged once per 10 minutes;
 *   - only the super admin reads the log;
 *   - requests: create (scope + city + partner checks), partner sees the need but
 *     never the client, answers "none" / links a flat of their own, CRM list
 *     shows answers, close/reopen, 7-day expiry;
 *   - the 9:30 digest gives the super admin yesterday's counts per head;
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
  furnishing text default '', created_at timestamptz default now());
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
await db.exec(SQL); // re-run safe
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

console.log("\nClients");
const seen = (await as(head, "select name from public.crm_clients order by name")).rows.map((r) => r.name);
check(seen.join() === "Asha", "head sees only live priority clients in their city", seen.join());
check((await as(mgr, "select count(*)::int n from public.crm_clients")).rows[0].n === 3, "manager still sees all clients");
await as(head, "update public.crm_clients set status = 'shared', note = 'sent 3' where name in ('Asha', 'Bala')");
const st = (await db.query("select name, status from public.crm_clients order by name")).rows;
check(st[0].status === "shared" && st[1].status === "fresh", "head updates a priority client, not a scheduled one");
await as(head, "delete from public.crm_clients where name = 'Asha'");
check((await db.query("select count(*)::int n from public.crm_clients where name = 'Asha'")).rows[0].n === 1, "head can't delete a client");
const cu = (await log("client_updated"))[0];
check(cu && cu.label === "Asha" && cu.detail.status?.[1] === "shared" && cu.detail.note?.[1] === "sent 3" && cu.city === "Bengaluru",
  "client change logged with what changed", JSON.stringify(cu));
await as(head, "insert into public.crm_activities (client_id, type, body) values ('aaaaaaaa-0000-0000-0000-000000000001', 'call', 'Picked up, wants HSR')");
check((await log("client_action"))[0]?.detail?.type === "call", "an action (call/note/outcome) is logged");
await as(head, "insert into public.crm_shortlists (client_id, property_id, shared_at) values ('aaaaaaaa-0000-0000-0000-000000000001', 'BLR1', now())");
const sh = (await log("flat_shared"))[0];
check(sh?.detail?.property_id === "BLR1" && /2 BHK/.test(sh.detail.flat), "a flat shared is logged", JSON.stringify(sh?.detail));
await as(mgr, "update public.crm_clients set temperature = 'hot' where name = 'Bala'");
check((await log("client_updated")).length === 1, "a manager's changes aren't logged");

console.log("\nFlats");
await as(head, "insert into public.inventory (property_id, city, area, flat_type, rent) values ('BLR2', 'Bengaluru', 'Koramangala', '3 BHK', 60000)");
check((await log("flat_added"))[0]?.entity_id === "BLR2", "a flat added is logged");
check(/row-level security|violates/.test(await fails(head, "insert into public.inventory (property_id, city) values ('MUM2', 'Mumbai')")), "head can't add a flat in another city");
await as(head, "update public.inventory set rent = 34000, status = 'published' where property_id = 'BLR1'");
await as(head, "update public.inventory set rent = 45000 where property_id = 'MUM1'");
const rents = Object.fromEntries((await db.query("select property_id, rent from public.inventory")).rows.map((r) => [r.property_id, r.rent]));
check(rents.BLR1 === 34000 && rents.MUM1 === 40000, "head edits flats in their city only", JSON.stringify(rents));
const ed = await log("flat_edited");
check(ed.length === 1 && JSON.stringify(ed[0].detail.rent) === "[35000,34000]" && !ed[0].detail.status, "edit logged with only the changed fields", JSON.stringify(ed[0]?.detail));
await as(head, "update public.inventory set rent = 34000 where property_id = 'BLR1'");
check((await log("flat_edited")).length === 1, "a no-change save isn't logged");
await as(head, "delete from public.inventory where property_id = 'BLR2'");
check((await db.query("select count(*)::int n from public.inventory where property_id = 'BLR2'")).rows[0].n === 1, "head can't delete a flat");
await as(head, "insert into public.steal_deals (week_start, property_id) values ('2026-12-14', 'BLR1')");
check((await log("deal_set"))[0]?.detail?.kind === "steal", "a deal set is logged");

console.log("\nTeam list");
const team = (await db.query("select * from public.crm_team_emails() e")).rows.map((r) => r.e);
check(!team.includes(HEAD) && team.includes(MGR) && team.includes(SUPER), "heads are off the team list", team.join());

console.log("\nViews");
await as(head, "select public.crm_log_view('view_client', 'client', 'aaaaaaaa-0000-0000-0000-000000000001', 'Asha')");
await as(head, "select public.crm_log_view('view_client', 'client', 'aaaaaaaa-0000-0000-0000-000000000001', 'Asha')");
const vc = await log("view_client");
check(vc.length === 1 && vc[0].city === "Bengaluru", "a view is logged once per 10 minutes");
await as(mgr, "select public.crm_log_view('view_client', 'client', 'aaaaaaaa-0000-0000-0000-000000000002', 'Bala')");
check((await log("view_client")).length === 1, "a manager's views aren't logged");
check(/Unknown/.test(await fails(head, "select public.crm_log_view('hack', 'client', 'x', 'y')")), "unknown view kinds are refused");

console.log("\nWho reads the log");
check((await as(head, "select count(*)::int n from public.crm_staff_activity")).rows[0].n === 0, "the head can't read their own log");
check((await as(mgr, "select count(*)::int n from public.crm_staff_activity")).rows[0].n === 0, "a manager can't read it");
check((await as(sup, "select count(*)::int n from public.crm_staff_activity")).rows[0].n > 5, "the super admin reads it");
check(/denied|permission/.test(await fails(head, "insert into public.crm_staff_activity (actor, kind) values ('x', 'y')")), "nobody writes the log directly");
check(/permission denied/.test(await fails(head, "select public.crm_head_log('flat_added', 'flat', 'x', 'fake')")), "the internal logger isn't callable");
const heads = (await as(sup, "select * from public.crm_inventory_heads()")).rows;
check(heads.length === 1 && heads[0].email === HEAD && heads[0].last_at, "the heads list for the tab");
check(/Not allowed/.test(await fails(mgr, "select * from public.crm_inventory_heads()")), "only the super admin lists heads");

console.log("\nRequests");
const pk = (await as(head, "select * from public.crm_inventory_request_partners('Bengaluru', '{HSR Layout}')")).rows;
check(pk.map((r) => r.name).join() === "Ravi,Sana" && pk[0].in_areas === 1, "picker: approved partners working the city, area flats first", JSON.stringify(pk.map((r) => [r.name, r.in_areas])));
check(/don't work/.test(await fails(head, "select * from public.crm_inventory_request_partners('Mumbai', '{}')")), "picker refuses a city the head doesn't work");
const create = `select public.crm_inventory_request_create($1, $2, $3, $4, $5, $6, $7, $8, $9, $10) id`;
const args = (city, partners) => [city, "aaaaaaaa-0000-0000-0000-000000000001", ["HSR Layout"], ["2 BHK"], 30000, 40000, "2027-01-05", "Semi-furnished", "Near BDA", partners];
check(/don't work/.test(await fails(head, create, args("Mumbai", [P2]))), "head can't send a request for another city");
check(/Pick at least one/.test(await fails(head, create, args("Bengaluru", []))), "a request needs a partner");
check(/Not allowed/.test(await fails(p1, create, args("Bengaluru", [P1]))), "a partner can't create a request");
const rid = (await as(head, create, args("Bengaluru", [P1, P2, P3]))).rows[0].id;
check(Boolean(rid), "head sends a request");
const tg = (await db.query("select broker_id from public.partner_inventory_request_targets where request_id = $1 order by broker_id", [rid])).rows.map((r) => r.broker_id);
check(tg.join() === [P1, P2].join(), "only approved partners working the city get it", tg.join());
const nt = (await db.query("select broker_id, title, body, link from public.partner_notifications where kind = 'inventory_request' order by broker_id")).rows;
check(nt.length === 2 && nt[0].link === "/requests" && /2 BHK · HSR Layout · ₹30,000–₹40,000 · semi-furnished · by 5 Jan/.test(nt[0].body), "partners are notified with the need", nt[0]?.body);
check(!/Asha|9800000001/.test(JSON.stringify(nt)), "the notification never names the client");
check((await log("request_sent"))[0]?.detail?.partners === 2, "the request is logged");
const mine = (await as(p1, "select public.partner_inventory_requests() r")).rows[0].r;
check(mine.length === 1 && mine[0].open && /HSR/.test(mine[0].line), "partner sees the request");
check(!/Asha|9800000001|client/.test(JSON.stringify(mine)), "partner never sees the client", JSON.stringify(mine));
check((await as(p2, "select public.partner_inventory_requests() r")).rows[0].r.length === 1, "the extra-city partner sees it too");
check((await as({ uid: P3, email: "p3@x" }, "select public.partner_inventory_requests() r")).rows[0].r.length === 0, "a suspended partner doesn't");
check(/not your flat/.test(await fails(p2, "select public.partner_inventory_request_link($1, 'BLR1')", [rid])), "a partner can't link someone else's flat");
await db.exec(`insert into public.inventory (property_id, city, area, flat_type, rent) values ('BLR3', 'Bengaluru', 'HSR Layout', '2 BHK', 36000);
  insert into public.partner_listings values ('BLR3', '${P1}')`);
await as(p1, "select public.partner_inventory_request_link($1, 'BLR3')", [rid]);
await as(p2, "select public.partner_inventory_request_respond($1, 'none')", [rid]);
const cn = (await db.query("select title from public.crm_notifications where type = 'inventory_request' and for_email = $1 order by title", [HEAD])).rows.map((r) => r.title);
check(cn.length === 2 && cn.some((t) => /Ravi added a flat/.test(t)) && cn.some((t) => /Sana has no flat/.test(t)), "the sender hears both answers", cn.join(" | "));
await as(head, "select public.crm_inventory_request_whatsapp($1, $2)", [rid, P1]);
const list = (await as(head, "select public.crm_inventory_requests('Bengaluru') r")).rows[0].r;
const ravi = list[0].partners.find((x) => x.name === "Ravi");
check(list.length === 1 && list[0].client_name === "Asha" && ravi.response === "added" && ravi.flats[0].property_id === "BLR3" && ravi.whatsapp_at,
  "the CRM list shows the client, answers, flats and WhatsApp", JSON.stringify(ravi));
check((await as(mgr, "select public.crm_inventory_requests(null) r")).rows[0].r.length === 1, "a manager sees requests too");
check((await log("request_whatsapp")).length === 1, "the WhatsApp tap is logged");
await as(head, "select public.crm_inventory_request_close($1)", [rid]);
check((await as(p1, "select public.partner_inventory_requests() r")).rows[0].r[0].open === false, "closed: the partner sees it closed");
await as(head, "select public.crm_inventory_request_close($1, true)", [rid]);
await db.query("update public.partner_inventory_requests set expires_at = now() - interval '1 minute' where id = $1", [rid]);
check((await as(head, "select public.crm_inventory_requests(null) r")).rows[0].r[0].status === "expired", "after 7 days it shows expired");

console.log("\n9:30 summary");
await db.exec(`insert into public.crm_staff_activity (actor, kind, at) values
  ('${HEAD}', 'flat_added', now() - interval '1 day'), ('${HEAD}', 'flat_added', now() - interval '1 day'), ('${HEAD}', 'flat_shared', now() - interval '1 day')`);
await db.exec("insert into public.follow_up_digests (day) values (current_date)");
const dg = (await db.query("select body from public.crm_notifications where type = 'inventory_heads' and for_email = $1", [SUPER])).rows;
check(dg.length === 1 && /head: 2 added · 0 edited · 0 requests · 1 shared/.test(dg[0].body), "the super admin gets yesterday's counts per head", dg[0]?.body);

console.log(passed ? "\nAll checks passed.\n" : "\nSOME CHECKS FAILED.\n");
process.exit(passed ? 0 : 1);
