/**
 * Apply crm_priority_sheet.sql (PGlite) over a stand-in CRM — with the real
 * functions it patches — and check:
 *   - launch: everyone still looking joins the sheet once; brokers, closed, Ice and Dormant don't;
 *   - new clients with a number join by themselves and go to the executive of their city with the fewest;
 *   - a calling executive reads and changes only their own clients, everywhere, and is not staff;
 *   - assign (one, many, split), cities respected, heads only;
 *   - cells, statuses (and the CRM's status with them), sending flats, adding a client;
 *   - hot picks and extra columns;
 *   - re-running the file is safe and brings nobody back.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const read = (f) => readFileSync(new URL(`../${f}`, import.meta.url), "utf8");
const cut = (f, name) => {
  const src = read(f);
  const at = src.indexOf(`create or replace function public.${name}`);
  if (at < 0) throw new Error(`${name} not in ${f}`);
  return src.slice(at, src.indexOf("$$;", at) + 3);
};
const SQL = read("crm_priority_sheet.sql");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || extra === "" ? "" : ` — ${typeof extra === "string" ? extra : JSON.stringify(extra)}`}`);
  if (!ok) passed = false;
};

const SUPER = "yatharth200018@gmail.com";
const HEAD = "head@moveazy.co.in", MGR = "mgr@moveazy.co.in", RIYA = "riya@moveazy.co.in", SAM = "sam@moveazy.co.in", MUM = "mum@moveazy.co.in";
const U1 = "11111111-1111-1111-1111-111111111111", PARTNER = "22222222-2222-2222-2222-222222222222";
const id = (n) => `aaaaaaaa-0000-0000-0000-${String(n).padStart(12, "0")}`;
const TOKEN = (n) => `mz${String(n).padStart(24, "0")}`;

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
alter table public.admin_roles enable row level security;
create table public.broker_partners (user_id uuid primary key references auth.users(id), name text default '', phone text default '', alt_phone text default '',
  status text default 'approved', created_at timestamptz default now());
create table public.crm_clients (id uuid primary key default gen_random_uuid(), user_id uuid unique, name text default '', phone text default '', email text default '',
  source text default 'app', status text not null default 'fresh', temperature text, note text default '', note_by text default '', note_at timestamptz,
  dnp_count int not null default 0, assigned_to text default '', next_follow_up_at timestamptz, tags text[] default '{}',
  closed_reason text, closed_at timestamptz, payment_status text default 'none', attributed_to text not null default 'moveazy', via text default '',
  lead_type text not null default 'active', lead_type_at timestamptz, lead_type_by text not null default '', city text not null default 'Bengaluru',
  follow_up_note text not null default '', follow_up_by text not null default '', follow_up_set_at timestamptz, last_outcome text, last_outcome_at timestamptz,
  no_answer_streak int not null default 0, feedback_token text, referral_code text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now());
create table public.crm_brokers (id uuid primary key default gen_random_uuid(), name text, phone text);
create table public.crm_broker_marks (phone text primary key, client_id uuid);
create table public.crm_priority_clients (client_id uuid primary key references public.crm_clients (id) on delete cascade,
  active_from timestamptz not null default now(), added_by text default '', added_at timestamptz default now());
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade,
  actor_email text default '', type text default 'note', body text default '', meta jsonb default '{}', created_at timestamptz default now());
create table public.crm_client_requirements (client_id uuid primary key references public.crm_clients(id) on delete cascade, localities text[] default '{}',
  budget_min numeric, budget_max numeric, flat_types text[] default '{}', furnishing text default '', must_haves text[] default '{}', deal_breakers text[] default '{}',
  occupants text[] default '{}', move_in text default '', min_score int not null default 60, updated_by text default '', updated_at timestamptz default now());
create table public.user_requirements (user_id uuid primary key, localities text[] default '{}', budget_min numeric, budget_max numeric,
  flat_types text[] default '{}', must_haves text[] default '{}', deal_breakers text[] default '{}', occupants text[] default '{}');
create table public.crm_curated_shares (id uuid primary key default gen_random_uuid(), client_id uuid, token text unique, property_ids text[], shared_by text, agent_name text,
  created_at timestamptz default now(), status text default 'sent', sent_at timestamptz, updated_at timestamptz default now());
create table public.crm_shortlists (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id) on delete cascade,
  property_id text, status text default 'shortlisted', score_at_share int, shared_by text default '', shared_at timestamptz, opened_at timestamptz, curated_share_id uuid, reacted_at timestamptz,
  created_at timestamptz default now(), unique (client_id, property_id));
create table public.crm_settings (id text primary key, data jsonb);
insert into public.crm_settings values ('default', '{}');
create table public.visit_bookings (id uuid primary key default gen_random_uuid(), user_id uuid, property_id text, slot_at timestamptz, status text default 'scheduled',
  reminder_sent_at timestamptz, created_at timestamptz default now());
create table public.lead_intake (crm_client_id uuid, property_id text, created_at timestamptz, updated_at timestamptz);
create table public.listing_reactions (user_id uuid, property_id text, reaction text, updated_at timestamptz);
create table public.owner_buildings (id uuid primary key, name text, code text, area text);
create table public.ad_page_events (booking_id uuid, event text, target text, feedback text, note text, at timestamptz);
create table public.ad_visit_bookings (id uuid primary key default gen_random_uuid(), kind text, property_id text, building_id uuid, client_id uuid, name text default '', phone text,
  slot_at timestamptz, status text default 'scheduled', utm jsonb default '{}', property_ids text[] default '{}', created_at timestamptz default now(),
  reminder_sent_at timestamptz, reminder_sent_by text default '', confirmation_sent_at timestamptz, confirmation_sent_by text default '');
create function public.visit_ad_source(p jsonb) returns text language sql immutable as $$ select 'meta'::text $$;
create table public.inventory (property_id text primary key, city text not null default 'Bengaluru', area text default '', nearby_areas text[] default '{}', flat_type text default '',
  bedrooms int, rent int default 0, deposit int default 0, status text default 'published', title text default '', furnishing text default '', amenities text[] default '{}', house_rules text[] default '{}',
  occupants_allowed text[] default '{}', gender_pref text default '', cover_image_url text default '', unit_no text, unit_order int, phone text default '', poster_name text default '', created_at timestamptz default now());
${cut("lead_intake.sql", "normalize_mobile(")}
${cut("multi_city.sql", "normalize_city(")}
create function public.is_super_admin() returns boolean language sql stable security definer set search_path = public
  as $$ select lower(coalesce(auth.jwt() ->> 'email', '')) = '${SUPER}' $$;
${cut("crm_schema.sql", "has_admin_scope(")}
${cut("crm_schema.sql", "is_crm_staff()")}
${cut("multi_city.sql", "crm_city_ok(")}
${cut("crm_mark_broker.sql", "crm_partner_on_phone(")}
${cut("lead_types.sql", "crm_lead_activate(")}
${cut("crm_follow_ups.sql", "follow_up_outcome_label(")}
${cut("crm_follow_ups.sql", "crm_follow_up_save(")}
${cut("crm_client_property_interest.sql", "crm_client_property_interest(")}
${cut("visit_ad_pages.sql", "crm_ad_visits(")}
${cut("visit_ad_pages.sql", "crm_ad_visit_stamp(")}
create function public.moved_in_first_name(p text) returns text language sql immutable as $$ select split_part(p, ' ', 1) $$;
create function public.moved_in_ensure_codes(p uuid) returns public.crm_clients language sql as $$ select * from public.crm_clients where id = p $$;
${cut("moved_in.sql", "crm_feedback_link(")}
${cut("city_inventory_head.sql", "crm_client_is_priority(")}
${cut("city_inventory_head.sql", "crm_head_flat_label(")}
create table public.head_log (kind text, id text);
create function public.crm_head_log(p_kind text, p_entity text, p_id text, p_label text, p_detail jsonb default '{}'::jsonb, p_city text default '')
  returns void language sql security definer as $$ insert into public.head_log values (p_kind, p_id) $$;
${cut("crm_follow_ups.sql", "crm_team_emails(")}
create function public.crm_priority_add(p_clients uuid[], p_from timestamptz default null) returns int language plpgsql security definer as $$
  begin if not public.has_admin_scope('crm.clients.write') then raise exception 'Not allowed.'; end if; return 1; end $$;

alter table public.crm_clients enable row level security;
create policy "crm read clients" on public.crm_clients for select to authenticated using (public.has_admin_scope('crm.clients.read.all')
  or (public.has_admin_scope('crm.clients.read.assigned') and lower(assigned_to) = lower(coalesce(auth.jwt() ->> 'email', ''))));
create policy "crm read priority clients" on public.crm_clients for select to authenticated
  using (public.has_admin_scope('crm.clients.read.priority') and public.crm_client_is_priority(id));
create policy "crm write clients" on public.crm_clients for insert to authenticated with check (public.has_admin_scope('crm.clients.write'));
create policy "crm update clients" on public.crm_clients for update to authenticated
  using (public.has_admin_scope('crm.clients.write') and (public.has_admin_scope('crm.clients.read.all') or lower(assigned_to) = lower(coalesce(auth.jwt() ->> 'email', ''))))
  with check (public.has_admin_scope('crm.clients.write'));
create policy "crm city access" on public.crm_clients as restrictive for all to authenticated
  using (not public.is_crm_staff() or public.crm_city_ok(city)) with check (not public.is_crm_staff() or public.crm_city_ok(city));
grant select, insert, update, delete on public.crm_clients to authenticated;
do $$ declare t text; begin
  foreach t in array array['crm_priority_clients','crm_activities','crm_shortlists','crm_client_requirements','crm_curated_shares','crm_settings','user_requirements','visit_bookings','inventory'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy "staff" on public.%I for all to authenticated using (public.is_crm_staff()) with check (public.is_crm_staff())', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop; end $$;

insert into auth.users values ('${U1}', 'u1@x'), ('${PARTNER}', 'p@x');
insert into public.broker_partners (user_id, name, phone) values ('${PARTNER}', 'Ravi', '9000000001');
insert into public.crm_brokers (name, phone) values ('Dir', '+91 90000 00002');
insert into public.admin_roles (email, role, scopes, cities) values
  ('${HEAD}', 'city_inventory_head', '{crm.clients.read.priority,crm.clients.write,crm.requirements.write,partners.manage}', '{Bengaluru}'),
  ('${MGR}', 'crm_manager', '{crm.clients.read.all,crm.clients.write,crm.requirements.write,partners.manage}', '{}');
insert into public.user_requirements (user_id, localities, budget_max, flat_types) values ('${U1}', '{HSR,Koramangala}', 30000, '{1 BHK}');
insert into public.crm_clients (id, user_id, name, phone, status, temperature, lead_type, city, attributed_to) values
  ('${id(1)}', '${U1}', 'Asha', '9800000001', 'fresh', null, 'active', 'Bengaluru', 'moveazy'),
  ('${id(2)}', null, 'Bala', '+91 98000 00002', 'shared', null, 'probable', 'Bengaluru', 'moveazy'),
  ('${id(3)}', null, 'Closed', '9800000003', 'closed_by_us', null, 'active', 'Bengaluru', 'moveazy'),
  ('${id(4)}', null, 'Icy', '9800000004', 'fresh', 'ice', 'active', 'Bengaluru', 'moveazy'),
  ('${id(5)}', null, 'Dorm', '9800000005', 'fresh', null, 'dormant', 'Bengaluru', 'moveazy'),
  ('${id(6)}', null, 'PartnerNo', '9000000001', 'fresh', null, 'active', 'Bengaluru', 'moveazy'),
  ('${id(7)}', null, 'DirNo', '9000000002', 'fresh', null, 'active', 'Bengaluru', 'moveazy'),
  ('${id(8)}', null, 'NoPhone', '', 'fresh', null, 'active', 'Bengaluru', 'moveazy'),
  ('${id(9)}', null, 'Theirs', '9800000009', 'fresh', null, 'active', 'Bengaluru', '${PARTNER}'),
  ('${id(10)}', null, 'Mumbaikar', '9800000010', 'fresh', null, 'active', 'Mumbai', 'moveazy');
insert into public.inventory (property_id, city, area, flat_type, rent, phone, poster_name) values
  ('F1', 'Bengaluru', 'HSR', '1 BHK', 24000, '9111111111', 'Owner One'), ('F2', 'Bengaluru', 'Agara', '1 BHK', 22000, '9111111112', 'Owner Two'),
  ('F3', 'Mumbai', 'Andheri', '1 BHK', 40000, '9111111113', 'Owner Three');
`);
await db.exec(SQL);

async function as(email, sql, params, uid = "") {
  await db.exec(`reset role; select set_config('test.uid', '${uid}', false), set_config('test.email', '${email}', false); set role authenticated;`);
  try { return (await db.query(sql, params)).rows; } finally { await db.exec("reset role; select set_config('test.email', '', false)"); }
}
const fails = async (email, sql, params) => { try { await as(email, sql, params); return ""; } catch (e) { return e.message; } };
const one = async (sql, params) => (await db.query(sql, params)).rows[0];
const client = (n) => one("select * from public.crm_clients where id = $1", [id(n)]);
const names = (rows) => rows.map((r) => r.name).sort().join();

console.log("\nLaunch");
const sheet = async () => names((await db.query("select c.name from public.crm_priority_clients p join public.crm_clients c on c.id = p.client_id")).rows);
check((await sheet()) === "Asha,Bala,Mumbaikar", "everyone still looking joins; closed, Ice, Dormant, brokers, no number and partners' own don't", await sheet());
await db.exec(`delete from public.crm_priority_clients where client_id = '${id(2)}'`);
await db.exec(SQL);
check((await sheet()) === "Asha,Mumbaikar", "the file applies twice, and a re-run brings nobody back", await sheet());
await db.exec(`insert into public.crm_priority_clients (client_id) values ('${id(2)}')`);

console.log("\nNew clients");
await db.exec("insert into public.crm_clients (id, name, phone) values ('" + id(20) + "', 'Early', '9700000020')");
check((await client(20)).assigned_to === "" && (await sheet()).includes("Early"), "joins by itself; with no executive yet, nobody has them");
await db.exec(`insert into public.admin_roles (email, role, scopes, cities) values
  ('${RIYA}', 'calling_executive', '{crm.clients.read.assigned,crm.sheet.work}', '{Bengaluru}'),
  ('${SAM}', 'calling_executive', '{crm.clients.read.assigned,crm.sheet.work}', '{Bengaluru}'),
  ('${MUM}', 'calling_executive', '{crm.clients.read.assigned,crm.sheet.work}', '{Mumbai}')`);
for (const n of [21, 22, 23, 24]) await db.exec(`insert into public.crm_clients (id, name, phone) values ('${id(n)}', 'New${n}', '97000000${n}')`);
const owners = (await db.query("select assigned_to, count(*)::int n from public.crm_clients where name like 'New2%' group by 1 order by 1")).rows;
check(owners.length === 2 && owners.every((o) => o.n === 2 && [RIYA, SAM].includes(o.assigned_to)), "new clients split evenly between the city's executives", owners);
await db.exec(`insert into public.crm_clients (id, name, phone) values ('${id(25)}', 'LateNo', ''), ('${id(26)}', 'Brk', '9000000002')`);
check((await client(25)).assigned_to === "" && !(await sheet()).includes("LateNo"), "no number: not on the sheet yet");
await db.exec(`update public.crm_clients set phone = '9700000025' where id = '${id(25)}'`);
check((await client(25)).assigned_to !== "" && (await sheet()).includes("LateNo"), "adding the number brings them in, with an owner");
check((await client(26)).assigned_to === "" && !(await sheet()).includes("Brk"), "a broker's number stays out");
await db.exec(`update public.crm_clients set city = 'Mumbai' where id = '${id(25)}'`);
check((await client(25)).assigned_to === MUM, "the city arriving later moves an untouched client to that city's executive", (await client(25)).assigned_to);
await db.exec(`insert into public.crm_clients (id, name, phone, attributed_to) values ('${id(27)}', 'TheirsToo', '9700000027', '${PARTNER}')`);
check((await client(27)).assigned_to === "" && !(await sheet()).includes("TheirsToo"), "a partner's own tenant is left alone");

console.log("\nAssigning");
const assign = (who, ids, to) => as(who, "select public.crm_sheet_assign($1::uuid[], $2) r", [ids, to]);
await assign(HEAD, [id(1), id(2)], RIYA);
check((await client(1)).assigned_to === RIYA && (await client(2)).assigned_to === RIYA, "a head gives two clients to Riya at once");
check(/Only a head/.test(await fails(RIYA, "select public.crm_sheet_assign($1::uuid[], $2)", [[id(1)], SAM])), "an executive can't assign");
check(/doesn't work in/.test(await fails(MGR, "select public.crm_sheet_assign($1::uuid[], $2)", [[id(10)], RIYA])), "not to somebody who doesn't work that city");
check(/isn't on the team/.test(await fails(MGR, "select public.crm_sheet_assign($1::uuid[], $2)", [[id(1)], "x@y.z"])), "not to a stranger");
const headTry = (await assign(HEAD, [id(10)], ""))[0].r;
check(headTry.length === 0, "a head can't touch another city's client");
const split = (await assign(MGR, [id(20), id(10)], "split"))[0].r;
check(split.length === 2 && split.find((x) => x.id === id(10)).assigned_to === MUM && [RIYA, SAM].includes(split.find((x) => x.id === id(20)).assigned_to), "split: each to their own city's executive", split);
const people = (await as(HEAD, "select public.crm_sheet_people() r"))[0].r;
check(people.filter((p) => p.exec).length === 3 && people.some((p) => p.email === MGR) && !people.some((p) => p.email === HEAD), "the assign list: executives, then the team", people);
const team = (await db.query("select * from public.crm_team_emails() e")).rows.map((r) => r.e);
check(!team.includes(RIYA) && !team.includes(HEAD) && team.includes(MGR), "executives are off the round-robin and summary list", team);

console.log("\nWhat an executive sees");
await db.exec(`update public.crm_clients set assigned_to = '' where name like 'New2%' or name = 'Early'; update public.crm_clients set assigned_to = '${SAM}' where id = '${id(21)}';
  insert into public.crm_activities (client_id, actor_email, type) values ('${id(1)}', '${MGR}', 'call'), ('${id(21)}', '${MGR}', 'call');
  insert into public.crm_shortlists (client_id, property_id, status, opened_at) values ('${id(1)}', 'F2', 'liked', now()), ('${id(21)}', 'F1', 'shared', now());
  insert into public.visit_bookings (user_id, property_id, slot_at) values ('${U1}', 'F1', now() + interval '1 day'), ('${PARTNER}', 'F1', now() + interval '1 day');
  insert into public.ad_visit_bookings (id, kind, property_id, client_id, phone, slot_at) values ('${id(91)}', 'flat', 'F1', '${id(1)}', '9800000001', now() + interval '1 day'), ('${id(92)}', 'flat', 'F1', '${id(21)}', '9700000021', now() + interval '1 day');`);
check(names(await as(RIYA, "select name from public.crm_clients")) === "Asha,Bala", "only their own clients", names(await as(RIYA, "select name from public.crm_clients")));
const count = async (who, t) => (await as(who, `select count(*)::int n from public.${t}`))[0].n;
check((await as(RIYA, "select distinct client_id from public.crm_activities")).every((r) => [id(1), id(2)].includes(r.client_id)) && (await count(RIYA, "crm_activities")) > 0, "only their history");
check((await count(RIYA, "crm_shortlists")) === 1 && (await count(RIYA, "visit_bookings")) === 1 && (await count(RIYA, "crm_priority_clients")) === 2, "only their shortlists, visits and sheet rows");
check((await count(RIYA, "user_requirements")) === 1 && (await count(SAM, "user_requirements")) === 0, "only their clients' own answers");
check((await count(RIYA, "crm_settings")) === 1 && (await count(RIYA, "admin_roles").catch(() => 0)) === 0, "the message templates, not the team list");
check((await count(RIYA, "inventory")) === 0 && (await count(RIYA, "crm_curated_shares")) === 0, "nothing staff-wide: not the flats table, nor other lists");
check((await as(RIYA, "select public.is_crm_staff() s"))[0].s === false && (await as(MGR, "select public.is_crm_staff() s"))[0].s === true, "to the database they are not staff; a manager still is");
check(/Not allowed/.test(await fails(RIYA, "select public.crm_priority_add($1::uuid[])", [[id(21)]])), "functions meant for staff refuse them");
const fl = (await as(RIYA, "select public.crm_exec_flats() r"))[0].r;
check(fl.length === 2 && !JSON.stringify(fl).includes("91111") && !JSON.stringify(fl).includes("Owner"), "the live flats of their cities, without the owner's name or number", fl);
check(/Not allowed/.test(await fails(U1, "select public.crm_exec_flats()")), "a tenant can't read that list");
check((await as(RIYA, "select distinct client_id from public.crm_client_property_interest()")).map((r) => r.client_id).join() === id(1), "flats browsed: their clients only");
check((await as(MGR, "select distinct client_id from public.crm_client_property_interest()")).length === 2, "a manager still reads everyone's");
const av = async (who) => (await as(who, "select public.crm_ad_visits(30) r"))[0].r.length;
check((await av(RIYA)) === 1 && (await av(MGR)) === 2, "ad visits: their clients only; a manager sees all");
await as(RIYA, "select public.crm_ad_visit_stamp($1, 'reminder')", [id(91)]);
check(/permission/.test(await fails(RIYA, "select public.crm_ad_visit_stamp($1, 'reminder')", [id(92)])), "marks a reminder on their own client's visit only");
check((await as(RIYA, "select public.crm_feedback_link($1) r", [id(1)]))[0].r.first_name === "Asha" && /not allowed/i.test(await fails(RIYA, "select public.crm_feedback_link($1)", [id(21)])), "the feedback link for their own clients only");
check((await as(RIYA, "select public.crm_my_cities() r"))[0].r.join() === "Bengaluru", "their cities");

console.log("\nWhat an executive changes");
await as(RIYA, "update public.crm_clients set temperature = 'hot' where id = any ($1::uuid[])", [[id(1), id(21)]]);
check((await client(1)).temperature === "hot" && (await client(21)).temperature === null, "their own client, not somebody else's");
check(/row-level security/.test(await fails(RIYA, "update public.crm_clients set assigned_to = $2 where id = $1", [id(1), SAM])), "can't hand a client to someone else");
check(/Only a head/.test(await fails(RIYA, "select public.crm_follow_up_save($1, $2)", [id(1), { owner: SAM }])), "nor through a follow-up");
check(/confirm a payment/.test(await fails(RIYA, "update public.crm_clients set payment_status = 'approved' where id = $1", [id(1)])), "can't confirm a payment");
check(/row-level security/.test(await fails(RIYA, "insert into public.crm_clients (name, phone) values ('x', '9700000099')")), "can't insert clients directly");
check(/row-level security/.test(await fails(RIYA, "insert into public.crm_activities (client_id, actor_email, type) values ($1, $2, 'call')", [id(21), RIYA])), "can't write on someone else's client");
check(/row-level security/.test(await fails(RIYA, "insert into public.crm_activities (client_id, actor_email, type) values ($1, $2, 'call')", [id(1), MGR])), "can't write as someone else");
await as(RIYA, "select public.crm_follow_up_save($1, $2)", [id(1), { outcome: "talked", next_at: "2030-01-01T04:30:00Z" }]);
check((await client(1)).last_outcome === "talked", "logs a call on their own client");
check(/Not allowed/.test(await fails(RIYA, "select public.crm_follow_up_save($1, $2)", [id(21), { outcome: "talked" }])), "but not on another's");

console.log("\nCells");
const set = (who, n, p) => as(who, "select public.crm_sheet_set($1, $2) r", [id(n), p]).then((r) => r[0].r);
const r1 = await set(RIYA, 1, { budget_max: 28000, budget_min: "" });
check(r1.requirement.budget_max === 28000 && r1.requirement.localities.join() === "HSR,Koramangala" && r1.requirement.flat_types.join() === "1 BHK", "the first edit keeps what the client answered themselves", r1.requirement);
const r2 = await set(RIYA, 1, { localities: ["HSR", " "], office: "Ecoworld", remark: "Wants a balcony", next_at: "2030-02-01T04:30:00Z" });
check(r2.requirement.localities.join() === "HSR" && r2.client.sheet_office === "Ecoworld" && r2.client.note === "Wants a balcony" && r2.client.note_by === RIYA && r2.client.next_follow_up_at.startsWith("2030-02-01"), "location, office, remark and follow-up", r2);
check(r2.requirement.budget_max === 28000, "cells not given stay as they were");
const r3 = await set(RIYA, 1, { visit_at: "2030-02-03T11:00:00Z" });
check(r3.client.status === "visit_pending" && r3.client.sheet_visit_at.startsWith("2030-02-03"), "a visit time moves the CRM's status to visit pending");
await db.exec(`update public.crm_clients set sheet_visit_meta = '{"reminder_sent_at":"x"}' where id = '${id(1)}'`);
check(JSON.stringify((await client(1)).sheet_visit_meta) !== "{}" && JSON.stringify((await set(RIYA, 1, { visit_at: "2030-02-04T11:00:00Z" })).client.sheet_visit_meta) === "{}", "a new time clears the reminder mark");
check(/isn't yours/.test(await fails(RIYA, "select public.crm_sheet_set($1, $2)", [id(21), { name: "x" }])), "not on another's client");
check(/isn't yours/.test(await fails(HEAD, "select public.crm_sheet_set($1, $2)", [id(10), { name: "x" }])), "nor a head on another city's");

console.log("\nStatus");
const status = (who, n, s) => as(who, "select public.crm_sheet_status($1, $2) r", [id(n), s]).then((r) => r[0].r);
let s = await status(RIYA, 2, "not_picked");
const tomorrow10 = (await one("select public.crm_sheet_day(1) d")).d.getTime();
check(s.sheet_status === "not_picked" && s.last_outcome === "not_picked" && new Date(s.next_follow_up_at).getTime() === tomorrow10, "not picked: logged as a call, back tomorrow at 10", s);
s = await status(RIYA, 2, "negotiating");
check(s.sheet_status === "negotiating" && s.status === "visit_pending", "negotiating moves the CRM's status along", s.status);
s = await status(RIYA, 2, "talked");
check(s.sheet_status === "talked" && s.status === "visit_pending", "going back a step shows what was picked");
await db.exec(`update public.crm_clients set status = 'shared' where id = '${id(2)}'`);
check((await client(2)).sheet_status === null, "a status changed elsewhere in the CRM wins on the sheet");
s = await status(RIYA, 1, "talked");
check(s.next_follow_up_at.startsWith("2030-02-01"), "a later follow-up already set is kept", s.next_follow_up_at);
s = await status(RIYA, 2, "not_interested");
check(s.temperature === "ice" && s.sheet_status === null && s.next_follow_up_at === null, "not interested: Ice, off the daily list");
s = await status(RIYA, 2, "talked");
check(s.temperature === null && s.sheet_status === "talked" && s.next_follow_up_at, "picked up again: back in the search", s);
s = await status(RIYA, 2, "found_elsewhere");
check(s.status === "closed_outside", "found elsewhere closes them outside");
s = await status(RIYA, 2, "new");
check(s.status === "fresh" && s.sheet_status === "new" && s.closed_at === null, "and New reopens them");
check(/Unknown/.test(await fails(RIYA, "select public.crm_sheet_status($1, 'zzz')", [id(2)])), "unknown statuses are refused");
await db.exec(`update public.crm_clients set assigned_to = '${RIYA}' where id = '${id(3)}'`);
check(/closed by us/.test(await fails(RIYA, "select public.crm_sheet_status($1, 'talked')", [id(3)])), "a client closed by us isn't reopened from here");

console.log("\nSending flats");
const send = (who, n, flats, t) => as(who, "select public.crm_sheet_send($1, $2, $3, 'Riya') r", [id(n), JSON.stringify(flats), TOKEN(t)]).then((r) => r[0].r);
const sent = await send(RIYA, 2, [{ id: "F2", score: 71.6 }, { id: "F1", score: 90 }], 1);
check(sent.client.status === "shared" && sent.client.sheet_status !== "new" && new Date(sent.client.next_follow_up_at).getTime() === tomorrow10, "status to flats shared, next follow-up tomorrow at 10", sent.client);
const share = await one("select * from public.crm_curated_shares where token = $1", [TOKEN(1)]);
check(share.property_ids.join() === "F2,F1" && share.status === "sent", "one link with the flats in the order picked");
check((await db.query("select * from public.crm_shortlists where client_id = $1 and shared_by = $2", [id(2), RIYA])).rows.length === 2, "both on the client's shortlist");
const act = await one("select * from public.crm_activities where client_id = $1 and type = 'whatsapp' order by created_at desc limit 1", [id(2)]);
check(act.actor_email === RIYA && act.meta.property_ids.length === 2 && /2 flats/.test(act.body), "logged with who and which flats", act);
await status(RIYA, 1, "negotiating");
const s1 = await send(RIYA, 1, [{ id: "F2", score: 60 }], 2);
check(s1.client.sheet_status === "negotiating" && (await one("select status from public.crm_shortlists where client_id = $1 and property_id = 'F2'", [id(1)])).status === "liked", "a later stage, and a like they gave, aren't lost");
check(/between 1 and 20/.test(await fails(RIYA, "select public.crm_sheet_send($1, '[]', $2)", [id(1), TOKEN(3)])), "nothing picked: refused");
check(/Bad link/.test(await fails(RIYA, `select public.crm_sheet_send($1, '[{"id":"F1"}]', 'short')`, [id(1)])), "a guessable link is refused");
check(/isn't yours/.test(await fails(RIYA, `select public.crm_sheet_send($1, '[{"id":"F1"}]', $2)`, [id(21), TOKEN(4)])), "not to another's client");

console.log("\nHot picks");
const hot = (who, f, on) => as(who, "select public.crm_hot_pick_set($1, $2)", [f, on]);
await hot(RIYA, "F1", true); await hot(RIYA, "F1", true); await hot(HEAD, "F2", true);
check((await count(SAM, "crm_hot_picks")) === 2, "anyone on the sheet marks them; everyone sees them");
check(/don't work in/.test(await fails(RIYA, "select public.crm_hot_pick_set('F3', true)")), "only in their cities");
check((await count(U1, "crm_hot_picks")) === 0 && /Not allowed/.test(await fails(U1, "select public.crm_hot_pick_set('F1', false)")), "not for tenants");
await db.exec("update public.inventory set status = 'rented' where property_id = 'F1'");
check((await count(SAM, "crm_hot_picks")) === 1, "a flat rented out stops being one");
check(/isn't live/.test(await fails(RIYA, "select public.crm_hot_pick_set('F1', true)")), "and can't be marked again");
check(/rented out/.test(await fails(RIYA, `select public.crm_sheet_send($1, '[{"id":"F1"}]', $2)`, [id(1), TOKEN(5)])), "nor sent");
await hot(SAM, "F2", false);
check((await count(SAM, "crm_hot_picks")) === 0, "unmarked by anyone");

console.log("\nExtra columns");
const col = (who, cid, label, rm = false) => as(who, "select public.crm_sheet_column_save($1, $2, $3) r", [cid, label, rm]).then((r) => r[0].r);
let cols = await col(HEAD, null, " Parking ");
check(cols.length === 1 && cols[0].label === "Parking", "a head adds a column");
check(/Only a head/.test(await fails(RIYA, "select public.crm_sheet_column_save(null, 'X')")), "an executive can't");
check(/already a column/.test(await fails(MGR, "select public.crm_sheet_column_save(null, 'parking')")), "no two with one name");
await as(RIYA, "select public.crm_sheet_cell_set($1, $2, 'Needs 1')", [id(1), cols[0].id]);
check((await as(RIYA, "select value from public.crm_sheet_cells"))[0].value === "Needs 1" && (await count(SAM, "crm_sheet_cells")) === 0, "an executive fills it in, for their clients, and others don't see it");
check(/isn't yours/.test(await fails(SAM, "select public.crm_sheet_cell_set($1, $2, 'x')", [id(1), cols[0].id])), "not for another's");
cols = await col(MGR, cols[0].id, "Car parking");
check(cols[0].label === "Car parking", "renamed");
const cid = cols[0].id;
cols = await col(MGR, cid, "", true);
check(cols.length === 0 && (await one("select count(*)::int n from public.crm_sheet_cells")).n === 1, "removed, with what was typed kept");
check(/was removed/.test(await fails(RIYA, "select public.crm_sheet_cell_set($1, $2, 'x')", [id(1), cid])), "and no longer filled in");

console.log("\nAdding a client");
const add = (who, p) => as(who, "select public.crm_sheet_add($1) r", [p]).then((r) => r[0].r);
const a1 = await add(RIYA, { name: "Megh", phone: "+91 76673 38102", city: "Bengaluru", localities: ["HSR"], budget_max: 45000, flat_types: ["3 BHK"] });
check(a1.existed === false && a1.client.assigned_to === RIYA && a1.client.phone === "7667338102" && a1.client.lead_type === "active" && a1.requirement.budget_max === 45000, "an executive's new client is theirs", a1);
check((await sheet()).includes("Megh"), "and is on the sheet");
check((await add(RIYA, { name: "M", phone: "7667338102" })).existed === true && (await one("select count(*)::int n from public.crm_clients where phone = '7667338102'")).n === 1, "the same number again is the same client");
check(/already with riya/.test(await fails(SAM, "select public.crm_sheet_add($1)", [{ phone: "7667338102" }])), "somebody else's client stays theirs");
check(/broker partner/.test(await fails(RIYA, "select public.crm_sheet_add($1)", [{ phone: "9800000009" }])), "a partner's own tenant is refused");
check(/10-digit/.test(await fails(RIYA, "select public.crm_sheet_add($1)", [{ phone: "12345" }])), "a bad number is refused");
check(/don't work in/.test(await fails(RIYA, "select public.crm_sheet_add($1)", [{ phone: "9700000077", city: "Mumbai" }])), "not in a city they don't work");
const a2 = await add(HEAD, { name: "Pratik", phone: "8793594861", city: "Bengaluru" });
check([RIYA, SAM].includes(a2.client.assigned_to), "one a head adds goes to an executive by itself", a2.client.assigned_to);
check(/Not allowed/.test(await fails(U1, "select public.crm_sheet_add($1)", [{ phone: "9700000078" }])), "a tenant can't add anyone");

console.log("\nOthers are untouched");
check((await count(MGR, "crm_clients")) === (await one("select count(*)::int n from public.crm_clients")).n, "a manager still sees every client");
check((await as(HEAD, "select distinct city from public.crm_clients")).every((r) => r.city === "Bengaluru"), "a head: the sheet's clients in their cities");
const anon = await db.query("select p.proname from pg_proc p where p.pronamespace = 'public'::regnamespace and (p.proname like 'crm_sheet%' or p.proname like 'crm_exec%' or p.proname like 'crm_hot%') and has_function_privilege('anon', p.oid, 'execute')");
check(anon.rows.length === 0, "signed-out visitors can call none of it", anon.rows);

console.log(passed ? "\nAll checks passed." : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
