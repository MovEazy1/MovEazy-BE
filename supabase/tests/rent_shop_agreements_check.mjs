/**
 * rent_shop_agreements.sql over rent_agreements.sql (PGlite): the shop making,
 * sharing, completing, editing and renewing its own agreements; what the open
 * link shows; who sees the Aadhaar; the super admin's record of each shop's agreements; and online
 * requests still working as before.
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
// white-box read as the bootstrap superuser (bypasses RLS); jsonb comes back already parsed
const raw = async (sql) => { await db.exec("reset role"); return (await db.query(sql)).rows; };
const rawOne = async (sql) => { const r = await raw(sql); return r[0] ? Object.values(r[0])[0] : undefined; };

const U = (n) => `d2222222-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const SUPER   = { uid: U(1), email: "boss@moveazy.co.in", staff: true, super: true };
const STAFF   = { uid: U(2), email: "ops@moveazy.co.in", staff: true };
const TENANT  = { uid: U(3), email: "tenant@x.in" };
const OWNER   = { uid: U(4), email: "owner@x.in" };
const VENDOR  = { uid: U(5), email: "vendor@hsr.in" };
const STRANGER= { uid: U(6), email: "nobody@x.in" };

const db = new PGlite();
await db.exec(PRELUDE);

// users + profiles (owner/tenant verified mobiles, for party matching by phone)
await db.exec(`
insert into auth.users (id, email) values
  ('${SUPER.uid}','${SUPER.email}'),('${STAFF.uid}','${STAFF.email}'),('${TENANT.uid}','${TENANT.email}'),
  ('${OWNER.uid}','${OWNER.email}'),('${VENDOR.uid}','${VENDOR.email}'),('${STRANGER.uid}','${STRANGER.email}');
insert into public.user_profiles (id, email, name, phone) values
  ('${TENANT.uid}','${TENANT.email}','Tenant','9800000011'),
  ('${OWNER.uid}','${OWNER.email}','Owner','9800000022');`);

// multi-city helper stubs (the real ones live in multi_city.sql)
await db.exec(`
create table public.cities (name text primary key, ncr boolean not null default false);
insert into public.cities (name) values ('Bengaluru'),('Mumbai'),('Pune');
create function public.normalize_city(p text) returns text language sql immutable as $$
  select case lower(trim(coalesce(p,'')))
    when 'bengaluru' then 'Bengaluru' when 'bangalore' then 'Bengaluru'
    when 'mumbai' then 'Mumbai' when 'bombay' then 'Mumbai' when 'pune' then 'Pune'
    else '' end $$;
create function public.city_of_area(p_area text, p_hint text) returns text language sql stable as $$
  select case when lower(coalesce(p_area,'')) in ('hsr','koramangala','hsr layout') then 'Bengaluru' else '' end $$;
create function public.crm_city_ok(p_city text) returns boolean language sql stable as $$
  select public.is_crm_staff() $$;`);

// normalize_mobile (real body, from lead_intake.sql)
await db.exec(`
create function public.normalize_mobile(raw text) returns text language plpgsql immutable as $$
declare digits text := regexp_replace(coalesce(raw,''),'\\D','','g'); local text;
begin
  local := case when length(digits) > 10 and left(digits,2)='91' then right(digits,10) else digits end;
  return case when local ~ '^[6-9]\\d{9}$' then local else '' end;
end $$;`);

// minimal storage schema so the file's bucket + policies apply
await db.exec(`
create schema if not exists storage;
grant usage on schema storage to anon, authenticated;
create table storage.buckets (id text primary key, name text, public boolean);
create table storage.objects (id uuid primary key default gen_random_uuid(), bucket_id text, name text);
alter table storage.objects enable row level security;
grant select, insert, update on storage.objects to authenticated;`);

await db.exec(file("rent_agreements.sql"));
// the partner's number, and the number lock's rule as number_lock.sql had it before
await db.exec(`
create table if not exists public.broker_partners (user_id uuid primary key, name text default '', phone text not null default '');
create or replace function public.pn_reveal_reason(p_ten text) returns text language plpgsql stable security definer set search_path = public as $f$
begin
  if exists (select 1 from public.rent_agreement_parties p join public.rent_agreements a on a.id = p.agreement_id
              where a.vendor_id = public.rent_vendor_id()
                and a.status in ('with_vendor', 'ready_to_sign', 'partially_signed') and p.mobile = p_ten) then return 'their agreement'; end if;
  return null;
end $f$;`);
await db.exec(file("rent_shop_agreements.sql"));
await db.exec(file("rent_shop_agreements.sql")); // safe to re-run
console.log("applied rent_shop_agreements.sql (twice)\n");


const q = (o) => `'${JSON.stringify(o).replace(/'/g, "''")}'::jsonb`;
const call = async (who, sql) => { const r = await as(db, who, `select ${sql} as j`); return { j: r.rows?.[0]?.j, err: r.error?.message || "" }; };
const BROKER = { uid: "77777777-7777-4777-8777-777777777777", email: "broker@b.in" };
const FAKE = { uid: "88888888-8888-4888-8888-888888888888", email: "fake@b.in" };
const VENDOR2 = { uid: "99999999-9999-4999-8999-999999999999", email: "shop2@v.in" };
const ANON = { role: "anon" };
await db.exec(`insert into auth.users (id, email) values ('${BROKER.uid}','${BROKER.email}'),('${FAKE.uid}','${FAKE.email}'),('${VENDOR2.uid}','${VENDOR2.email}');
insert into public.user_profiles (id, email, name, phone) values ('${FAKE.uid}','${FAKE.email}','Fake','9800000011');
insert into public.broker_partners (user_id, name, phone) values ('${BROKER.uid}','Broker','+91 98000 00033');`);
await call(SUPER, `public.crm_rent_vendor_save(${q({ name: "HSR Deeds", email: VENDOR.email, city: "Bengaluru" })})`);
await call(SUPER, `public.crm_rent_vendor_save(${q({ name: "Other", email: VENDOR2.email, city: "Bengaluru" })})`);

const base = {
  client_key: "aaaaaaaa-0000-4000-8000-000000000001", city: "Bengaluru", rent: 19950, deposit: 75000, start_date: "2026-08-12", duration_months: 11,
  aadhaar: "656181411249", details: { address: "No. 14, Ground Floor, HSR Layout, 560102", area: "HSR Layout", flat_type: "1 BHK" },
  owner: { name: "Nanda R", mobile: "", email: "" }, tenant: { name: "Sam", mobile: "98000 00011", email: "TENANT.other@x.in" },
  broker: { name: "Raj", mobile: "9800000033", email: "" },
};
console.log("── making one");
check((await call(STRANGER, `public.rent_shop_save(${q(base)})`)).err !== "", "only a shop can make one");
for (const [why, patch] of [["tenant mobile", { tenant: { name: "Sam", mobile: "12345" } }], ["owner name", { owner: { name: " " } }], ["rent", { rent: "" }],
  ["address", { details: {} }], ["start date", { start_date: "" }], ["Aadhaar length", { aadhaar: "1234" }],
  ["broker mobile", { broker: { name: "R", mobile: "99" } }], ["email", { owner: { name: "N", email: "x@" } }]])
  check((await call(VENDOR, `public.rent_shop_save(${q({ ...base, client_key: null, ...patch })})`)).err !== "", `refuses a bad ${why}`);
check((await rawOne(`select count(*) from public.rent_agreements`)) == 0, "a refused one leaves nothing behind");
const made = await call(VENDOR, `public.rent_shop_save(${q(base)})`);
const id = made.j?.id;
check(made.j?.status === "created" && made.j.source === "shop" && made.j.price === 0, "made, not shared yet, free", made.err);
check(made.j?.tenant_aadhaar === "6561 8141 1249", "Aadhaar kept as 4-4-4");
check(String(made.j?.renewal_date).startsWith("2027-07-12"), "ends after 11 months", made.j?.renewal_date);
check(!/map_/.test(JSON.stringify(made.j)) && (await rawOne(`select count(*) from information_schema.columns where table_name = 'rent_agreements' and column_name like 'map%'`)) == 0, "no map link asked for or kept");
check((await call(VENDOR, `public.rent_shop_save(${q(base)})`)).j?.id === id && (await rawOne(`select count(*) from public.rent_agreements`)) == 1, "a second tap on Save makes no second one");
const tok = Object.fromEntries(made.j.parties.map((p) => [p.role, p.sign_token]));
check(Object.keys(tok).join() === "owner,tenant,broker" && new Set(Object.values(tok)).size === 3, "a link each for owner, tenant, broker");
check((await call(VENDOR, `public.rent_shop_counts()`)).j?.created === 1, "counted under made");

console.log("── the link");
const shared = await call(ANON, `public.rent_shared('${tok.tenant}')`);
check(shared.j?.role === "tenant" && shared.j.tenant_aadhaar === "XXXX XXXX 1249" && shared.j.owner_name === "Nanda R", "opens signed out, Aadhaar hidden", shared.err);
check(!/98000|@|sign_token/.test(JSON.stringify(shared.j)), "no mobile, email or other link in it");
check((await call(ANON, `public.rent_shared('${"0".repeat(32)}')`)).err !== "" && (await call(ANON, `public.rent_shared('%')`)).err !== "", "a wrong link opens nothing");
for (const f of ["rent_my_new()", "rent_shop_counts()", "crm_rent_shop_records()", `rent_my_document('${id}')`, `rent_share_claim('${tok.tenant}')`, `rent_vendor_queue(null)`])
  check((await call(ANON, `public.${f}`)).err !== "", `signed out can't call ${f.split("(")[0]}`);
for (const f of ["rent_doc_json", "rent_keep_version", "rent_party_match", "rent_shop_get", "rent_vendor_update"])
  check((await rawOne(`select bool_or(has_function_privilege('authenticated', p.oid, 'execute')) from pg_proc p where p.proname = '${f}'`)) === false, `${f} is internal`);

console.log("── in the apps");
check((await call(BROKER, `public.rent_my_new()`)).j?.[0]?.role === "broker", "the broker's app shows it as new (partner number)");
check((await call(TENANT, `public.rent_my_new()`)).j?.length === 0, "opened from the link: no longer new for the tenant");
const mineT = (await call(TENANT, `public.rent_my_agreements()`)).j;
check(mineT?.length === 1 && mineT[0].my_party.role === "tenant" && !mineT[0].my_party.sign_token && mineT[0].tenant_aadhaar == null, "in the tenant's list, without a link or Aadhaar");
check((await call(FAKE, `public.rent_my_document('${id}')`)).j?.tenant_aadhaar === "XXXX XXXX 1249", "matched only by a typed mobile: Aadhaar hidden");
await call(TENANT, `public.rent_share_claim('${tok.tenant}')`);
check((await call(TENANT, `public.rent_my_document('${id}')`)).j?.tenant_aadhaar === "XXXX XXXX 1249", "after opening their link: still hidden");
await call(FAKE, `public.rent_share_claim('${tok.tenant}')`);
check((await rawOne(`select uid from public.rent_agreement_parties where sign_token = '${tok.tenant}'`)) === TENANT.uid, "the first account keeps it");
await call(VENDOR, `public.rent_share_claim('${tok.owner}')`);
check((await rawOne(`select uid from public.rent_agreement_parties where sign_token = '${tok.owner}'`)) == null, "the shop opening a link doesn't take it");
check((await call(STRANGER, `public.rent_my_document('${id}')`)).err !== "" && (await call(STRANGER, `public.rent_my_agreements()`)).j?.length === 0, "a stranger sees nothing");
check((await call(TENANT, `public.rent_agreement('${id}')`)).err !== "", "rent_agreement doesn't answer the people on a shop's");
check((await call(TENANT, `public.rent_sign_view('${tok.tenant}')`)).err !== "", "a shop's link doesn't open the e-sign page");

console.log("── steps and edits");
check((await call(VENDOR2, `public.rent_shop_step('${id}','share')`)).err !== "" && (await call(VENDOR2, `public.rent_shop_save(${q({ ...base, id })})`)).err !== "" && (await call(VENDOR2, `public.rent_vendor_agreement('${id}')`)).err !== "", "another shop can't touch or read it");
check((await call(VENDOR, `public.rent_shop_save(${q({ ...base, id, rent: 20000 })})`)).j?.version === 1, "an edit before sharing keeps version 1");
check((await call(VENDOR, `public.rent_shop_step('${id}','share')`)).j?.status === "shared", "shared");
check((await call(VENDOR, `public.rent_shop_step('${id}','complete')`)).j?.status === "completed", "marked completed");
const ed = await call(VENDOR, `public.rent_shop_save(${q({ ...base, id, rent: 21000, broker: {} })})`);
check(ed.j?.status === "completed" && ed.j.version === 2 && ed.j.edited_at, "edited after completing: version 2, still completed", ed.err);
check(ed.j?.parties.length === 2 && ed.j.parties[1].sign_token === tok.tenant && ed.j.tenant_aadhaar === "6561 8141 1249", "same link; broker taken off; the shop still has the whole Aadhaar");
check((await call(ANON, `public.rent_shared('${tok.tenant}')`)).j?.rent === 21000, "the link shows the new version");
check((await call(ANON, `public.rent_shared('${tok.broker}')`)).err !== "", "the removed broker's link stops");
check((await call(VENDOR, `public.rent_shop_step('${id}','cancel')`)).err !== "", "a completed one can't be cancelled");
const vers = (await call(SUPER, `public.crm_rent_versions('${id}')`)).j;
check(vers?.length === 1 && vers[0].snapshot.rent === 20000 && !JSON.stringify(vers).includes(tok.tenant), "the older version is kept, without links");

console.log("── renewals");
await raw(`update public.rent_agreements set renewal_date = current_date + 10 where id = '${id}'`);
check((await call(VENDOR, `public.rent_vendor_queue('renewals')`)).j?.length === 1, "due in 10 days: in Renewals");
const ren = await call(VENDOR, `public.rent_shop_save(${q({ ...base, client_key: "aaaaaaaa-0000-4000-8000-000000000002", renewed_from: id })})`);
check(ren.j?.status === "created" && (await call(VENDOR, `public.rent_shop_counts()`)).j?.renewals === 0, "renewed: leaves the list", ren.err);
check((await call(SUPER, `public.crm_rent_shop_records()`)).j?.total === 2, "both the old one and its renewal are on record");
await call(VENDOR, `public.rent_shop_step('${ren.j.id}','cancel')`);
check((await call(VENDOR, `public.rent_shop_counts()`)).j?.renewals === 1, "renewal cancelled: due again");
check((await call(ANON, `public.rent_shared('${ren.j.parties[1].sign_token}')`)).err.includes("withdrawn"), "a cancelled one's link stops");

console.log("── who else sees them");
check((await call(STAFF, `public.crm_rent_shop_records()`)).err !== "" && (await call(STAFF, `public.crm_rent_versions('${id}')`)).err !== "", "the shops' records are for super admins");
check((await call(STAFF, `public.crm_rent_list()`)).j?.length === 0 && (await call(STAFF, `public.crm_rent_detail('${id}')`)).err !== "" && (await call(STAFF, `public.rent_agreement('${id}')`)).err !== "", "other staff don't see a shop's agreements");
const flats = (await call(SUPER, `public.crm_rent_shop_records('Bengaluru', null, 'nanda')`)).j;
check(flats?.total === 1 && flats.rows[0].shop && flats.rows[0].renewal_date && flats.rows[0].parties[0].name === "Nanda R" && !/map_|aadhaar/.test(JSON.stringify(flats)), "found by the owner's name, with its shop; no map, no Aadhaar");
const byShop = async (e) => (await call(SUPER, `public.crm_rent_shop_records(null, '${await rawOne(`select id from public.rent_vendors where email = '${e}'`)}')`)).j?.total;
check((await byShop(VENDOR.email)) === 1 && (await byShop(VENDOR2.email)) === 0, "one shop's records only");
check((await call(SUPER, `public.crm_rent_shop_records('Mumbai')`)).j?.total === 0 && (await call(SUPER, `public.crm_rent_shop_records(null, null, '%')`)).j?.total === 0, "city filter; % is just a character");
check((await call(VENDOR, `public.pn_reveal_reason('9800000011')`)).j === "their agreement" && (await call(VENDOR2, `public.pn_reveal_reason('9800000011')`)).j == null, "number lock: the shop may message its own people only");

console.log("── online requests as before");
const on = await call(TENANT, `public.rent_request(${q({ city: "Bengaluru", role: "tenant", rent: 30000, deposit: 1, start_date: "2026-12-01", owner: { name: "O", email: OWNER.email, mobile: "9800000022" }, tenant: { name: "T", email: TENANT.email, mobile: "9800000011" }, details: { address: "x", occupants: [{ name: "Pat" }] } })})`);
const oid = on.j.id;
await raw(`update public.rent_agreements set vendor_id = (select id from public.rent_vendors where email = '${VENDOR.email}') where id = '${oid}'`);
await call(SUPER, `public.crm_rent_mark_paid('${oid}')`);
check((await call(VENDOR, `public.rent_vendor_queue('requests')`)).j?.length === 1, "in Online requests");
const up = async (f) => call(VENDOR, `public.rent_vendor_upload('${oid}','${oid}/${f}','${f}')`);
let u = await up("a.pdf");
check(u.j?.status === "ready_to_sign", "PDF uploaded → ready to sign", u.err);
const ot = u.j.parties.map((p) => p.sign_token);
check((await call(TENANT, `public.rent_my_agreements()`)).j.find((x) => x.id === oid)?.my_party.sign_token === ot[1], "the tenant still gets their sign link");
await call(OWNER, `public.rent_sign_view('${ot[0]}')`); await call(OWNER, `public.rent_sign('${ot[0]}','typed','O')`);
check((await call(TENANT, `public.rent_sign('${ot[1]}','typed','T')`)).j?.status === "completed", "both signed → completed");
check((await call(ANON, `public.rent_shared('${ot[1]}')`)).err !== "", "an e-sign link doesn't open without signing in");
u = await up("b.pdf");
check(u.j?.status === "ready_to_sign" && u.j.parties.every((p) => !p.signed) && u.j.version === 2, "a new PDF after signing: both sign again", u.err);
const oe = await call(VENDOR, `public.rent_shop_save(${q({ ...base, client_key: null, id: oid, owner: { name: "O2", mobile: "9800000022", email: OWNER.email } })})`);
check(oe.j?.status === "with_vendor" && !oe.j.has_document && oe.j.details.occupants?.length === 1 && oe.j.version === 3 && oe.j.parties.length === 2, "corrected details: back to be uploaded, the rest kept", oe.err);
check((await call(SUPER, `public.crm_rent_shop_records()`)).j?.total === 1, "online requests aren't in the shops' records");
check((await as(db, VENDOR, `select * from public.rent_agreement_versions`)).error != null, "no direct read of versions");

console.log(`\n${passed ? "ALL PASSED" : "SOME FAILED"}`);
process.exit(passed ? 0 : 1);
