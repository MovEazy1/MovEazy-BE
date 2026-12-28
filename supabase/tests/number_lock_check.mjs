/**
 * Apply number_lock.sql (PGlite) and check:
 *   - who must go through the gateway, and that pn_pre_request turns their
 *     direct calls away (and lets the gateway, tenants, the owner's two
 *     accounts and the public through) — and never breaks on odd input;
 *   - each reveal rule: staff (own client, someone else's, unassigned → claim,
 *     flat they handle, partner they work with), partners (own lead, not
 *     theirs, group member, outsider), owners (tenant → connect, own building),
 *     vendors (open vs finished agreement), own number, the full viewers;
 *   - connect: the request reaches the flat's handler (else the city head),
 *     who may then reveal both numbers; done closes it;
 *   - every ask is logged; keys are for the service role only;
 *   - re-running the file is safe.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const SQL = readFileSync(new URL("../number_lock.sql", import.meta.url), "utf8");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};

const SUPER = "yatharth200018@gmail.com";
const INST = "yatharthinstinct@gmail.com";
const STAFF = "staff@moveazy.co.in";
const STAFF2 = "staff2@moveazy.co.in";
const HEAD = "head@moveazy.co.in";
const U = (n) => `00000000-0000-0000-0000-00000000000${n}`;
const PARTNER = U(1), PARTNER2 = U(2), OUTSIDER_P = U(3), OWNER = U(4), TENANT = U(5), VENDOR_U = U(6), STAFF_U = U(7), SUPER_U = U(8);

const db = new PGlite();
await db.exec(`
create role anon; create role authenticated; create role service_role; create role authenticator;
create schema auth;
create table auth.users (id uuid primary key, email text, phone text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create function public.is_super_admin() returns boolean language sql stable as $$ select lower(coalesce(auth.jwt() ->> 'email', '')) = '${SUPER}' $$;
create function public.crm_city_ok(c text) returns boolean language sql stable as $$ select true $$;
create function public.crm_head_flat_label(p text) returns text language sql stable as $$ select coalesce(nullif(p, ''), '') $$;
create table public.number_log (kind text, phone text, who text);
create table public.admin_roles (email text primary key, role text default 'crm_manager', scopes text[] default '{x}', cities text[] default '{}', created_at timestamptz default now());
create table public.crm_clients (id uuid primary key default gen_random_uuid(), name text default '', phone text default '', assigned_to text default '', city text default 'Bengaluru', created_at timestamptz default now());
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid, actor_email text, type text, body text, meta jsonb, created_at timestamptz default now());
create table public.crm_notifications (id uuid primary key default gen_random_uuid(), for_email text, type text, title text, body text, client_id uuid, actor_email text, read_at timestamptz, created_at timestamptz default now());
create table public.crm_staff_activity (id bigserial, at timestamptz default now(), actor text, city text, kind text, entity text, entity_id text, label text, detail jsonb);
create table public.crm_shortlists (id uuid primary key default gen_random_uuid(), client_id uuid, property_id text);
create table public.crm_curated_shares (id uuid primary key default gen_random_uuid(), client_id uuid, property_ids text[]);
create table public.crm_brokers (id uuid primary key default gen_random_uuid(), name text, phone text, created_by text);
create table public.crm_broker_marks (phone text, marked_by text);
create table public.inventory (property_id text primary key, code text, poster_id uuid, owner_id uuid, broker_id uuid, building_id uuid, city text default 'Bengaluru', phone text, poster_phone text, poster_phone2 text);
create table public.inventory_private (property_id text primary key, created_by text, owner_phone text, poc_phone text);
create table public.inventory_brokers (property_id text, position int, broker_id uuid);
create table public.partner_listings (property_id text, broker_id uuid);
create table public.partner_property_contacts (property_id text, phone text);
create table public.society_flats (property_id text, building_id uuid, owner_phone text, created_by uuid);
create table public.society_members (id uuid primary key default gen_random_uuid(), building_id uuid, user_id uuid, phone text, status text default 'active');
create table public.owner_buildings (id uuid primary key default gen_random_uuid(), owner_id uuid, broker_id uuid, owner_phone text, poster_phone text, poster_phone2 text, caretaker_phone text, manager_phone text, instant_poc_phone text);
create table public.owner_accounts (user_id uuid primary key, name text, phone text);
create table public.user_profiles (id uuid primary key, name text, phone text);
create table public.profiles (id uuid primary key, phone text);
create table public.broker_partners (user_id uuid primary key, name text, phone text, alt_phone text, city text);
create table public.partner_leads (broker_id uuid, phone text);
create table public.partner_tenants (broker_id uuid, phone text);
create table public.hunters (broker_id uuid, phone text);
create table public.partner_lead_assignments (id uuid primary key default gen_random_uuid(), client_id uuid, broker_id uuid);
create table public.owner_building_leads (id uuid primary key default gen_random_uuid(), building_id uuid, name text, phone text, broker_id uuid);
create table public.broker_whatsapp_contacts (broker_id uuid, customer_phone text);
create table public.society_leads (partner_id uuid, phone text);
create table public.society_prospect_contacts (partner_id uuid, phone text);
create table public.partner_group_pending (added_by uuid, phone text);
create table public.partner_group_members (group_id uuid, user_id uuid);
create table public.building_tenant_tracks (building_id uuid, name text, phone text, created_by text, client_id uuid);
create table public.building_call_events (building_id uuid, name text, phone text);
create table public.ad_visit_bookings (property_id text, building_id uuid, client_id uuid, name text, phone text);
create table public.tenants (property_id text, poster_id uuid, name text, phone text);
create table public.rent_vendors (id uuid primary key default gen_random_uuid(), email text, phone text);
create table public.rent_agreements (id uuid primary key default gen_random_uuid(), vendor_id uuid, status text, source text not null default 'online');
create table public.rent_agreement_parties (agreement_id uuid, mobile text);
create function public.crm_is_watched_staff() returns boolean language sql stable as $$
  select not public.is_super_admin() and exists (select 1 from public.admin_roles r where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', ''))) $$;
create function public.crm_log_number(k text, p text, pg text) returns void language sql as $$ insert into public.number_log values (k, p, lower(coalesce(auth.jwt() ->> 'email', ''))) $$;
`);

await db.exec(SQL);
await db.exec(SQL); // twice: idempotent
check(true, "applies, and re-applies");

const G = (await db.query(`select pn_gateway_keys() k`)).rows[0].k;
check(/^[0-9a-f]{64}$/.test(G.gate), "gate key made once");
const G2 = (await db.query(`select pn_gateway_keys() k`)).rows[0].k;
check(G2.gate === G.gate, "re-running keeps the same keys");

// Stand-ins.
const A1 = (await db.query(`select pn_aliases_for('{9880144556,9880144557,12345}') m`)).rows[0].m;
check(/^598\d{4}556$/.test(A1["9880144556"]) && /^598\d{4}557$/.test(A1["9880144557"]) && !A1["12345"], "stand-ins: 5 + first two + four + last three; non-numbers skipped", JSON.stringify(A1));
const A2 = (await db.query(`select pn_aliases_for('{9880144556}') m`)).rows[0].m;
check(A2["9880144556"] === A1["9880144556"], "the same number keeps its stand-in");
const R1 = (await db.query(`select pn_reals_for(array['${A1["9880144556"]}', '5000000000']) m`)).rows[0].m;
check(R1[A1["9880144556"]] === "9880144556" && !R1["5000000000"], "stand-in back to the number; unknown ones left out");
await db.exec(`select pn_aliases_for(array(select '98' || lpad(g::text, 5, '0') || '210' from generate_series(1, 300) g))`);
check((await db.query(`select count(distinct alias10)::int n from pn_private.aliases where real10 like '98%210'`)).rows[0].n === 300, "300 numbers sharing first and last digits still get distinct stand-ins");

// People and data.
const B1 = "aaaaaaaa-0000-0000-0000-000000000001";
const GRP = "bbbbbbbb-0000-0000-0000-000000000001";
await db.exec(`
insert into admin_roles (email) values ('${STAFF}'), ('${STAFF2}'), ('${INST}');
insert into admin_roles (email, role, cities) values ('${HEAD}', 'city_inventory_head', '{Mumbai}');
insert into auth.users values ('${STAFF_U}', '${STAFF}', null), ('${SUPER_U}', '${SUPER}', null);
insert into broker_partners values ('${PARTNER}', 'P1', '9000000001', null, 'Bengaluru'), ('${PARTNER2}', 'P2', '9000000002', null, 'Bengaluru'), ('${OUTSIDER_P}', 'P3', '9000000003', null, 'Bengaluru');
insert into partner_group_members values ('${GRP}', '${PARTNER}'), ('${GRP}', '${PARTNER2}');
insert into crm_clients (id, name, phone, assigned_to) values
  ('cccccccc-0000-0000-0000-000000000001', 'Mine', '+91 98801-44556', '${STAFF}'),
  ('cccccccc-0000-0000-0000-000000000002', 'Theirs', '9880100002', '${STAFF2}'),
  ('cccccccc-0000-0000-0000-000000000003', 'Nobody', '9880100003', ''),
  ('cccccccc-0000-0000-0000-000000000004', 'Given', '9880100004', '${STAFF2}');
insert into partner_lead_assignments (client_id, broker_id) values ('cccccccc-0000-0000-0000-000000000004', '${PARTNER}');
insert into partner_leads values ('${PARTNER}', '7000000001');
insert into owner_accounts values ('${OWNER}', 'Owner O', '9100000004');
insert into owner_buildings (id, owner_id, caretaker_phone) values ('${B1}', '${OWNER}', '9100000099');
insert into inventory (property_id, poster_id, building_id, poster_phone, broker_id) values ('MZ-AAAAAA', '${OWNER}', '${B1}', '9100000004', '${PARTNER2}');
insert into inventory (property_id, city, poster_phone) values ('MZ-BBBBBB', 'Bengaluru', '9200000001'), ('MZ-MUMBAI', 'Mumbai', '9200000002');
insert into inventory_private (property_id, created_by, owner_phone) values ('MZ-BBBBBB', '${STAFF}', '9200000011'), ('MZ-AAAAAA', '${STAFF2}', null);
insert into owner_building_leads (building_id, name, phone) values ('${B1}', 'Visitor V', '8000000001');
insert into rent_vendors (id, email) values ('dddddddd-0000-0000-0000-000000000001', 'vendor@x.in');
insert into rent_agreements (id, vendor_id, status) values ('eeeeeeee-0000-0000-0000-000000000001', 'dddddddd-0000-0000-0000-000000000001', 'with_vendor'),
  ('eeeeeeee-0000-0000-0000-000000000002', 'dddddddd-0000-0000-0000-000000000001', 'completed');
insert into rent_agreement_parties values ('eeeeeeee-0000-0000-0000-000000000001', '9300000001'), ('eeeeeeee-0000-0000-0000-000000000002', '9300000002');
insert into user_profiles values ('${TENANT}', 'Tenant', '9400000001');
`);

const as = async (uid, email) => {
  await db.exec(`select set_config('test.uid', '${uid ?? ""}', false), set_config('test.email', '${email ?? ""}', false)`);
};
const one = async (sql) => (await db.query(sql)).rows[0];
const reveal = async (phone, page = "") => (await one(`select pn_reveal('${phone}', 'show', '${page}') r`)).r;

/* ── Gateway ─────────────────────────────────────────────────────────────── */
const req = async (role, headers) => {
  await db.exec(`select set_config('request.jwt.claims', '${JSON.stringify({ role })}', false),
                        set_config('request.headers', '${JSON.stringify(headers ?? {})}', false)`);
  try { await db.query(`select pn_pre_request()`); return "pass"; } catch (e) { return e.message; }
};
await as(STAFF_U, STAFF);
check((await one(`select pn_my_mode() m`)).m === "gate", "staff: gate mode");
check((await req("authenticated")) === "MZGATE", "staff calling directly is turned away");
check((await req("authenticated", { "x-mz-gate": G.gate })) === "pass", "staff through the gateway passes");
check((await req("authenticated", { "x-mz-gate": "wrong" })) === "MZGATE", "a made-up gate header doesn't pass");
await db.exec(`select set_config('request.headers', 'not json', false)`);
let odd = "pass";
try { await db.query(`select pn_pre_request()`); } catch (e) { odd = e.message; }
check(odd === "pass", "broken headers never break the API (lets it through)");
await as(TENANT, "tenant@x.in");
check((await one(`select pn_my_mode() m`)).m === "direct", "tenant: direct");
check((await req("authenticated")) === "pass", "tenant calls directly");
await as(null, null);
check((await req("anon")) === "pass", "the public (anon) is untouched");
await as(SUPER_U, SUPER);
check((await one(`select pn_my_mode() m`)).m === "full" && (await req("authenticated")) === "pass", "super admin: full, direct");
await as(U(9), INST);
check((await one(`select pn_my_mode() m`)).m === "full" && (await req("authenticated")) === "pass", "yatharthinstinct: full, direct (though on the team)");
await as(PARTNER, "p1@x.in");
check((await one(`select pn_my_mode() m`)).m === "gate", "partner: gate");
await as(OWNER, "owner@x.in");
check((await one(`select pn_my_mode() m`)).m === "gate", "owner: gate");
await as(VENDOR_U, "vendor@x.in");
check((await one(`select pn_my_mode() m`)).m === "gate", "rent vendor: gate");

/* ── Staff ───────────────────────────────────────────────────────────────── */
await as(STAFF_U, STAFF);
let r = await reveal("9880144556", "/crm/clients");
check(r.ok && r.phone === "9880144556" && r.rule === "own client", "staff: own client shows", JSON.stringify(r));
check((await one(`select count(*)::int n from number_log where phone = '9880144556' and who = '${STAFF}'`)).n === 1, "staff: the reveal shows in Staff activity");
r = await reveal("9880100002");
check(!r.ok && r.reason === "not_yours" && !r.phone, "staff: someone else's client is refused", JSON.stringify(r));
r = await reveal("9880100004");
check(!r.ok, "staff: a client given to a partner but owned by another staff is refused");
r = await reveal("9880100003");
check(!r.ok && r.reason === "claim", "staff: an unassigned lead says take it first");
r = (await one(`select pn_claim('9880100003', '/crm') r`)).r;
check(r.ok && r.phone === "9880100003", "staff: taking it shows the number", JSON.stringify(r));
check((await one(`select assigned_to a from crm_clients where id = 'cccccccc-0000-0000-0000-000000000003'`)).a === STAFF, "staff: the lead is now theirs");
await as(U(9), STAFF2);
await db.exec(`update auth.users set email = email`);
r = await reveal("9880100003");
check(!r.ok && r.reason === "not_yours", "another staff can't take it after", JSON.stringify(r));
await as(STAFF_U, STAFF);
r = await reveal("9200000011");
check(r.ok && r.rule === "flat they handle", "staff: owner of a flat they uploaded shows", JSON.stringify(r));
r = await reveal("9200000002");
check(!r.ok, "staff: an owner in another city's flat is refused");
await as(U(9), HEAD);
r = await reveal("9200000002");
check(r.ok && r.rule === "flat they handle", "city head: flats in their city show", JSON.stringify(r));
await as(U(9), STAFF2);
r = await reveal("9000000002");
check(r.ok && r.rule === "partner they work with", "staff: partner on a flat they handle shows", JSON.stringify(r));
r = await reveal("9000000003");
check(!r.ok, "staff: an unrelated partner is refused");

/* ── Partners ────────────────────────────────────────────────────────────── */
await as(PARTNER, "p1@x.in");
r = await reveal("7000000001");
check(r.ok && r.rule === "lead given to them", "partner: own lead shows", JSON.stringify(r));
r = await reveal("9880100004");
check(r.ok && r.rule === "lead given to them", "partner: client assigned to them shows", JSON.stringify(r));
r = await reveal("9880144556");
check(!r.ok && r.reason === "not_yours", "partner: anybody else's client is refused");
r = await reveal("9000000002");
check(r.ok && r.rule === "partner in their group or deal", "partner: group member shows", JSON.stringify(r));
r = await reveal("9000000003");
check(!r.ok, "partner: a partner outside their groups is refused");
r = await reveal("9000000001");
check(r.ok && r.rule === "own number", "partner: their own number shows");
check((await one(`select count(*)::int n from number_log where who = 'p1@x.in'`)).n === 0, "partners don't fill the staff log");

/* ── Owners ──────────────────────────────────────────────────────────────── */
await as(OWNER, "owner@x.in");
r = await reveal("8000000001", "/owners/buildings");
check(!r.ok && r.reason === "owner", "owner: a visitor's number is refused, connect offered", JSON.stringify(r));
r = await reveal("9100000099");
check(r.ok && r.rule === "their building", "owner: their own caretaker shows");
r = await reveal("9000000002");
check(r.ok && r.rule === "partner on their flat", "owner: the partner on their flat shows", JSON.stringify(r));
r = await reveal("9880144556");
check(!r.ok && r.reason === "not_yours", "owner: an unrelated number: no connect");
r = (await one(`select pn_connect('8000000001', '/owners/buildings') r`)).r;
check(r.ok && r.id, "owner: ask to connect", JSON.stringify(r));
r = (await one(`select pn_connect('8000000001', '/owners/buildings') r`)).r;
check(r.ok && r.already, "owner: asking twice doesn't duplicate");
const cr = await one(`select * from pn_connect_requests`);
check(cr.handler === STAFF2 && cr.person_name === "Visitor V", "connect goes to the flat's handler", `${cr.handler} ${cr.person_name}`);
check((await one(`select count(*)::int n from crm_notifications where type = 'owner_connect' and for_email in ('${STAFF2}', '${SUPER}')`)).n === 2,
  "handler and super admin are notified");
let refused = false;
try { await db.query(`select pn_connect('8000000001')`); } catch { refused = true; }
check(!refused, "(owner may call connect)");
await as(U(9), STAFF2);
r = await reveal("8000000001");
check(r.ok && r.rule === "connect request", "handler may reveal the visitor while the request is open", JSON.stringify(r));
r = await reveal("9100000004");
check(r.ok, "handler may reveal the owner");
check((await one(`select pn_connect_list() l`)).l.length === 1, "handler sees it in their list");
await db.query(`select pn_connect_done('${cr.id}')`);
r = await reveal("8000000001");
check(!r.ok, "after done, the visitor locks again");
await as(STAFF_U, STAFF);
refused = false;
try { await db.query(`select pn_connect('8000000001')`); } catch { refused = true; }
check(refused, "staff can't file owner connect requests");

/* ── Vendors, tenants, full viewers ──────────────────────────────────────── */
await as(VENDOR_U, "vendor@x.in");
check((await reveal("9300000001")).ok, "vendor: party on an open agreement shows");
check(!(await reveal("9300000002")).ok, "vendor: party on a finished agreement is refused");
await as(TENANT, "tenant@x.in");
check(!(await reveal("9880144556")).ok, "tenant: someone else's number is refused");
check((await reveal("9400000001")).ok, "tenant: own number shows");
await as(SUPER_U, SUPER);
const before = (await one(`select count(*)::int n from pn_reveal_log`)).n;
check((await reveal("9880100002")).ok, "super admin: anything");
check((await one(`select count(*)::int n from pn_reveal_log`)).n === before, "super admin's asks aren't logged");
check((await one(`select count(*)::int n from pn_reveal_log where not allowed`)).n > 5, "refusals are logged too");
check((await reveal("12345")).reason === "bad", "a non-number is refused as bad");

/* ── Access ──────────────────────────────────────────────────────────────── */
const exec = async (role, fn) => (await one(`select has_function_privilege('${role}', '${fn}', 'execute') x`)).x;
check(!(await exec("authenticated", "public.pn_gateway_keys()")) && !(await exec("anon", "public.pn_gateway_keys()")), "keys: not for signed-in users or the public");
check(await exec("service_role", "public.pn_gateway_keys()"), "keys: the service role (gateway) can read them");
check(!(await exec("authenticated", "public.pn_reals_for(text[])")) && !(await exec("anon", "public.pn_reals_for(text[])")), "stand-ins can't be turned back by signed-in users or the public");
check(!(await exec("authenticated", "public.pn_aliases_for(text[])")), "nor made by them");
check(await exec("service_role", "public.pn_reals_for(text[])"), "the gateway can");
check(!(await exec("anon", "public.pn_reveal(text, text, text)")), "reveal: not for the public");
check(await exec("anon", "public.pn_pre_request()"), "pre-request runs for everyone");
check(!(await exec("authenticated", "public.pn_rule(text)")), "the rules themselves aren't callable");

console.log(passed ? "\nnumber_lock: all checks passed" : "\nnumber_lock: FAILED");
process.exit(passed ? 0 : 1);
