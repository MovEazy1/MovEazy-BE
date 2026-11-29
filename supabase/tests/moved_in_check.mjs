/**
 * Apply moved_in.sql (PGlite) over light stand-ins for the CRM, inventory and
 * partner tables, and check: the page by link and by sign-in, flat details for
 * Closed by us only, feedback once + locked + reopen, partner rating only when a
 * partner handled it, lost reasons only for Closed outside, the referral claim
 * rules, the payout trigger (create / drop pending / keep paid), UPI, the CRM
 * list and averages, and who may call what.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED TO APPLY: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const SQL = readFileSync(new URL("../moved_in.sql", import.meta.url), "utf8");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};

const db = new PGlite();
async function as(who, sql) {
  await db.exec(`reset role; select set_config('test.uid', '${who.uid ?? ""}', false), set_config('test.email', '${who.email ?? ""}', false),
    set_config('test.staff', '${who.staff ? "on" : ""}', false), set_config('test.super', '${who.super ? "on" : ""}', false),
    set_config('test.scopes', '${who.scopes ?? ""}', false); set role ${who.role ?? "authenticated"};`);
  try { return { rows: (await db.query(sql)).rows, error: null }; } catch (e) { return { rows: null, error: e }; } finally { await db.exec("reset role"); }
}
const one = (r) => (r.rows?.[0] ? Object.values(r.rows[0])[0] : undefined);
const raw = async (sql) => { await db.exec("reset role"); return (await db.query(sql)).rows; };
const rawOne = async (sql) => { const r = await raw(sql); return r[0] ? Object.values(r[0])[0] : undefined; };

const U = (n) => `a1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const C = (n) => `c1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const SUPER = { uid: U(1), email: "boss@moveazy.co.in", staff: true, super: true };
const STAFF = { uid: U(2), email: "ops@moveazy.co.in", staff: true, scopes: "crm.clients.write" };
const VIEWER = { uid: U(3), email: "view@moveazy.co.in", staff: true };
const ASHA = { uid: U(4), email: "asha@x.in" };      // closed by us, signed in
const FRIEND = { uid: U(5), email: "friend@x.in" };  // referred friend
const OTHER = { uid: U(6), email: "other@x.in" };
const ANON = { role: "anon" };
const PARTNER = U(7);

await db.exec(`
create role anon; create role authenticated;
grant usage on schema public to anon, authenticated;
create schema auth; grant usage on schema auth to anon, authenticated;
create table auth.users (id uuid primary key, email text);
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create function public.is_super_admin() returns boolean language sql stable as $$ select coalesce(current_setting('test.super', true), '') = 'on' $$;
create function public.is_crm_staff() returns boolean language sql stable as $$ select coalesce(current_setting('test.staff', true), '') = 'on' $$;
create function public.has_admin_scope(s text) returns boolean language sql stable
  as $$ select public.is_super_admin() or s = any(string_to_array(coalesce(current_setting('test.scopes', true), ''), ',')) $$;
create function public.crm_city_ok(p_city text) returns boolean language sql stable as $$ select public.is_crm_staff() $$;
create function public.normalize_mobile(raw text) returns text language plpgsql immutable as $$
declare digits text := regexp_replace(coalesce(raw,''),'\\D','','g'); local text;
begin
  local := case when length(digits) > 10 and left(digits,2)='91' then right(digits,10) else digits end;
  return case when local ~ '^[6-9]\\d{9}$' then local else '' end;
end $$;

create table public.crm_clients (id uuid primary key default gen_random_uuid(), user_id uuid unique, name text default '', phone text default '',
  email text default '', status text not null default 'fresh', city text not null default 'Bengaluru', closed_property_id text, closed_rent numeric,
  closed_at timestamptz, created_at timestamptz default now(), updated_at timestamptz default now());
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id),
  actor_email text default '', type text default 'note', body text default '', meta jsonb default '{}', created_at timestamptz default now());
create table public.crm_client_requirements (client_id uuid primary key, localities text[] default '{}');
create table public.owner_buildings (id uuid primary key, name text default '');
create table public.inventory (property_id text primary key, title text default '', flat_type text default '', furnishing text default '',
  area text default '', city text default 'Bengaluru', full_address text default '', rent numeric default 0, deposit numeric default 0, building_id uuid);
create table public.inventory_private (property_id text primary key, poc_name text not null default '', poc_phone text not null default '', owner_phone text not null default '');
create table public.broker_partners (user_id uuid primary key, name text not null default '');
create table public.partner_lead_assignments (id uuid primary key default gen_random_uuid(), client_id uuid, broker_id uuid,
  status text default 'assigned', updated_at timestamptz default now());

insert into auth.users (id, email) values ('${U(7)}', 'partner@x.in');
insert into public.owner_buildings values ('b1111111-0000-0000-0000-000000000001', 'Sunrise Residency');
insert into public.inventory values ('MZ-AAA111', 'Sunny 2BHK', '2 BHK', 'Semi furnished', 'HSR Layout', 'Bengaluru', '12, 5th Main, HSR', 40000, 120000, 'b1111111-0000-0000-0000-000000000001');
insert into public.inventory_private values ('MZ-AAA111', 'Ravi Kumar', '9811111111', '9822222222');
insert into public.broker_partners values ('${PARTNER}', 'Raju Broker');
insert into public.crm_clients (id, user_id, name, phone, email, status, closed_property_id, closed_rent, closed_at) values
  ('${C(1)}', '${ASHA.uid}', 'Asha Rao', '9800000001', 'asha@x.in', 'closed_by_us', 'mz-aaa111', 41000, now()),
  ('${C(2)}', null, 'Bala Outside', '9800000002', '', 'closed_outside', null, null, now()),
  ('${C(3)}', '${FRIEND.uid}', 'Farah Friend', '9800000003', '', 'fresh', null, null, null),
  ('${C(4)}', '${OTHER.uid}', 'Open Lead', '9800000004', '', 'shared', null, null, null);
insert into public.partner_lead_assignments (client_id, broker_id, status) values ('${C(1)}', '${PARTNER}', 'closed');
`);

await db.exec(SQL);
check(true, "moved_in.sql applies");
await db.exec(SQL);
check(true, "and re-applies");

console.log("\nthe page");
let r = await as(ANON, "select public.moved_in_page('nope-not-a-token-at-all')");
check(one(r)?.ok === false, "a wrong token shows nothing");
r = await as(OTHER, "select public.moved_in_page(null)");
check(one(r)?.reason === "not_closed", "a signed-in client still searching gets no moved-in page", JSON.stringify(one(r)));
r = await as(STAFF, `select public.crm_feedback_link('${C(1)}')`);
const link = one(r);
check(link?.token?.length === 32 && /^[0-9A-F]{6}$/.test(link?.referral_code), "CRM gets a link token and a referral code", JSON.stringify(link));
const again = one(await as(STAFF, `select public.crm_feedback_link('${C(1)}')`));
check(again.token === link.token && again.referral_code === link.referral_code, "asking again returns the same link");
r = await as(VIEWER, `select public.crm_feedback_link('${C(1)}')`);
check(r.error?.code === "42501", "staff without clients.write cannot make links");
r = await as(ANON, `select public.crm_feedback_link('${C(1)}')`);
check(!!r.error, "signed out cannot make links");

let page = one(await as(ANON, `select public.moved_in_page('${link.token}')`));
check(page?.ok && page.status === "closed_by_us" && page.first_name === "Asha", "the link opens Asha's page signed out", JSON.stringify(page));
check(page.flat?.building === "Sunrise Residency" && Number(page.flat.rent) === 41000 && page.flat.owner_phone === "9822222222" && page.flat.owner_name === "Ravi Kumar",
  "flat details: building, agreed rent, owner contact", JSON.stringify(page.flat));
check(page.partner?.name === "Raju Broker", "the partner who closed them is named");
check(page.can_submit === true && page.feedback === null, "no feedback yet, can submit");
check(page.rent_prefill?.tenant_name === "Asha Rao" && page.rent_prefill.area === "HSR Layout", "rent agreement prefill carries the flat and tenant");
const signed = one(await as(ASHA, "select public.moved_in_page(null)"));
check(signed?.ok && signed.referral.code === link.referral_code, "signed in, Asha sees the same page without a token");

await raw(`insert into public.crm_clients (id, name, status, closed_property_id, closed_rent) values ('${C(9)}', 'Typed Type', 'closed_by_us', '2 BHK ', 30000)`);
const typedLink = one(await as(STAFF, `select public.crm_feedback_link('${C(9)}')`));
const typed = one(await as(ANON, `select public.moved_in_page('${typedLink.token}')`));
check(typed.flat?.flat_type === "2 BHK" && Number(typed.flat.rent) === 30000 && !typed.flat.owner_phone,
  "no flat ID on the close: the card still shows type and rent", JSON.stringify(typed.flat));
await db.exec(`reset role; delete from public.crm_activities where client_id = '${C(9)}'; delete from public.crm_clients where id = '${C(9)}'`);

console.log("\nfeedback");
r = await as(ANON, `select public.moved_in_feedback('${link.token}', '{"speed":5,"coordination":4,"recommend":"moveazy"}')`);
check(r.error?.message?.includes("rate all three"), "all three ratings are required");
r = await as(ANON, `select public.moved_in_feedback('${link.token}', '{"speed":5,"coordination":4,"understanding":9,"recommend":"moveazy"}')`);
check(!!r.error, "ratings must be 1–5");
r = await as(ANON, `select public.moved_in_feedback('${link.token}', '{"speed":5,"coordination":4,"understanding":3,"recommend":"magicbricks"}')`);
check(r.error?.message?.includes("recommend"), "recommend must be one of the five");
r = await as(ANON, `select public.moved_in_feedback('${link.token}', '{"speed":5,"coordination":4,"understanding":3,"partner_rating":4,"recommend":"moveazy","lost_reason":"price","comment":"Quick and kind"}')`);
check(one(r)?.ok, "Asha submits", r.error?.message);
let fb = (await raw(`select * from public.client_feedback where client_id = '${C(1)}'`))[0];
check(fb.partner_id === PARTNER && fb.partner_rating === 4, "partner rating saved against the partner");
check(fb.lost_reason === "", "lost reason ignored for Closed by us");
check(fb.city === "Bengaluru" && fb.closed_status === "closed_by_us", "city and close type stamped");
const act = await rawOne(`select body from public.crm_activities where client_id = '${C(1)}' and meta->>'source' = 'moved_in_feedback'`);
check(act?.includes("speed 5") && act.includes("would recommend MovEazy") && act.includes("Quick and kind"), "answers land on the timeline", act);
r = await as(ANON, `select public.moved_in_feedback('${link.token}', '{"speed":1,"coordination":1,"understanding":1,"recommend":"none"}')`);
check(r.error?.message?.includes("already"), "a second submit is refused (locked)");
page = one(await as(ANON, `select public.moved_in_page('${link.token}')`));
check(page.can_submit === false && page.feedback?.speed === 5, "the page shows their answers, locked");
r = await as(VIEWER, `select public.crm_feedback_reopen('${C(1)}')`);
check(r.error?.code === "42501", "reopen needs clients.write");
await as(STAFF, `select public.crm_feedback_reopen('${C(1)}')`);
page = one(await as(ANON, `select public.moved_in_page('${link.token}')`));
check(page.can_submit === true, "CRM reopens it");
r = await as(ANON, `select public.moved_in_feedback('${link.token}', '{"speed":4,"coordination":4,"understanding":4,"partner_rating":4,"recommend":"moveazy"}')`);
check(one(r)?.ok && (await rawOne(`select speed from public.client_feedback where client_id = '${C(1)}'`)) === 4, "and the new answer replaces the old");

const bala = one(await as(STAFF, `select public.crm_feedback_link('${C(2)}')`));
page = one(await as(ANON, `select public.moved_in_page('${bala.token}')`));
check(page.status === "closed_outside" && page.flat === null && page.partner === null, "Closed outside: no flat card, no partner");
await as(ANON, `select public.moved_in_feedback('${bala.token}', '{"speed":2,"coordination":3,"understanding":2,"partner_rating":5,"recommend":"nobroker","lost_reason":"other","lost_other":"Moved city"}')`);
fb = (await raw(`select * from public.client_feedback where client_id = '${C(2)}'`))[0];
check(fb.partner_rating === null, "partner rating dropped when no partner handled them");
check(fb.lost_reason === "other" && fb.lost_other === "Moved city", "lost reason + other text saved for Closed outside");

console.log("\nreferral");
r = await as(ANON, `select public.referral_open('${link.referral_code.toLowerCase()}')`);
check(one(r)?.ok && one(r).first_name === "Asha", "the share link names the referrer (first name), case-insensitive");
r = await as(ANON, `select public.referral_claim('${link.referral_code}')`);
check(!!r.error, "signed out cannot claim");
r = await as(ASHA, `select public.referral_claim('${link.referral_code}')`);
check(one(r)?.reason === "self", "you cannot refer yourself");
r = await as(OTHER, `select public.referral_claim('ZZZZZZ')`);
check(one(r)?.reason === "bad_code", "a wrong code claims nothing");
r = await as(FRIEND, `select public.referral_claim('${link.referral_code}')`);
check(one(r)?.ok, "Farah claims Asha's code");
check((await rawOne(`select referred_by from public.crm_clients where id = '${C(3)}'`)) === C(1), "Farah is tagged Referred by Asha");
r = await as(FRIEND, `select public.referral_claim('${bala.referral_code}')`);
check(one(r)?.reason === "already" && (await rawOne(`select referred_by from public.crm_clients where id = '${C(3)}'`)) === C(1), "first code wins");
page = one(await as(ASHA, "select public.moved_in_page(null)"));
check(page.referral.joined === 1 && page.referral.moved_in === 0 && page.referral.needs_upi === false, "Asha sees 1 friend joined, no UPI asked yet", JSON.stringify(page.referral));
check(page.referral.friends[0].first_name === "Farah", "friends shown by first name only");

await raw(`update public.crm_clients set status = 'closed_by_us', closed_at = now() where id = '${C(3)}'`);
let pay = (await raw(`select * from public.referral_payouts where friend_id = '${C(3)}'`))[0];
check(pay?.status === "pending" && Number(pay.amount) === 1000 && pay.referrer_id === C(1), "Farah closing by us creates a ₹1,000 pending payout to Asha");
check(Number(await rawOne(`select referral_discount from public.crm_clients where id = '${C(3)}'`)) === 1000, "and ₹1,000 off Farah's brokerage");
page = one(await as(ASHA, "select public.moved_in_page(null)"));
check(page.referral.moved_in === 1 && Number(page.referral.pending) === 1000 && page.referral.needs_upi === true, "Asha now asked for her UPI");
r = await as(ASHA, "select public.moved_in_set_upi(null, 'not a upi')");
check(!!r.error, "a bad UPI is refused");
await as(ASHA, "select public.moved_in_set_upi(null, 'Asha@okhdfc')");
check((await rawOne(`select upi from public.referral_payouts where friend_id = '${C(3)}'`)) === "asha@okhdfc", "UPI copied to the pending payout");

await raw(`update public.crm_clients set status = 'shared' where id = '${C(3)}'`);
check((await rawOne(`select count(*)::int from public.referral_payouts where friend_id = '${C(3)}'`)) === 0, "moving Farah back out drops the pending payout");
await raw(`update public.crm_clients set status = 'closed_by_us' where id = '${C(3)}'`);
pay = (await raw(`select * from public.referral_payouts where friend_id = '${C(3)}'`))[0];
check(pay?.upi === "asha@okhdfc", "closing again recreates it, UPI carried over");

r = await as(STAFF, `select public.crm_referral_mark_paid('${pay.id}')`);
check(r.error?.code === "42501", "only the super admin marks paid");
await as(SUPER, `select public.crm_referral_mark_paid('${pay.id}')`);
check((await rawOne(`select status from public.referral_payouts where id = '${pay.id}'`)) === "paid", "super admin marks paid");
await raw(`update public.crm_clients set status = 'shared' where id = '${C(3)}'`);
check((await rawOne(`select count(*)::int from public.referral_payouts where friend_id = '${C(3)}'`)) === 1, "a paid payout is kept even if the friend moves back");
await raw(`update public.crm_clients set status = 'closed_by_us' where id = '${C(3)}'`);

r = await as(STAFF, `select public.crm_set_referred_by('${C(4)}', '${C(4)}')`);
check(!!r.error, "team cannot set a client as their own referrer");
await as(STAFF, `select public.crm_set_referred_by('${C(4)}', '${C(2)}')`);
check((await rawOne(`select referred_by from public.crm_clients where id = '${C(4)}'`)) === C(2), "team sets Referred by by hand");
r = await as(OTHER, `select public.referral_claim('${link.referral_code}')`);
check(one(r)?.reason === "already", "a hand-set referral is not overwritten by a claim");

console.log("\nCRM lists");
const list = one(await as(VIEWER, "select public.crm_feedback_list(null)"));
check(list?.summary?.count === 2 && Number(list.summary.speed) === 3 && list.summary.recommend.moveazy === 1 && list.summary.recommend.nobroker === 1,
  "feedback list: count, averages, recommend split", JSON.stringify(list?.summary));
check(list.summary.lost.other === 1, "lost reasons counted");
check(list.partners.length === 1 && list.partners[0].name === "Raju Broker", "partner scores grouped", JSON.stringify(list.partners));
check(list.rows[0].client_id && list.rows.length === 2, "rows listed");
r = await as(ASHA, "select public.crm_feedback_list(null)");
check(r.error?.code === "42501", "a tenant cannot read the feedback list");
const pays = one(await as(VIEWER, "select public.crm_referral_payouts()"));
check(pays.length === 1 && pays[0].referrer_name === "Asha Rao" && pays[0].friend_name === "Farah Friend", "referral payouts list");
r = await as(ANON, "select * from public.client_feedback");
check(!!r.error, "signed out cannot read feedback rows");
r = await as(ASHA, "select count(*)::int from public.client_feedback");
check(one(r) === 0, "a tenant sees no feedback rows directly");

console.log(passed ? "\nALL PASSED" : "\nSOME CHECKS FAILED");
process.exit(passed ? 0 : 1);
