/**
 * Apply rental_guide.sql (PGlite) over light stand-ins for the CRM, lead,
 * standard-rent and society tables, and check: the public read (settings +
 * area rents, no 'everywhere' row), the society list (codes only for listed
 * ones, hidden and other-city ones left out), CRM-only saving with its shape
 * checks, and "Send me flats" (Active, interest once, a note with the plan,
 * unknown visitors refused quietly). Run twice to prove it is re-runnable.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED TO APPLY: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const SQL = readFileSync(new URL("../rental_guide.sql", import.meta.url), "utf8");

let passed = true;
const check = (ok, why, extra = "") => {
  console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok || !extra ? "" : ` — ${extra}`}`);
  if (!ok) passed = false;
};

const db = new PGlite();
async function as(who, sql) {
  await db.exec(`reset role; select set_config('test.uid', '${who.uid ?? ""}', false), set_config('test.email', '${who.email ?? ""}', false),
    set_config('test.staff', '${who.staff ? "on" : ""}', false); set role ${who.role ?? "authenticated"};`);
  try { return { rows: (await db.query(sql)).rows, error: null }; } catch (e) { return { rows: null, error: e }; } finally { await db.exec("reset role"); }
}
const one = (r) => (r.rows?.[0] ? Object.values(r.rows[0])[0] : undefined);
const raw = async (sql) => { await db.exec("reset role"); return (await db.query(sql)).rows; };
const rawOne = async (sql) => { const r = await raw(sql); return r[0] ? Object.values(r[0])[0] : undefined; };

const U = (n) => `a1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const C = (n) => `c1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const STAFF = { uid: U(1), email: "ops@moveazy.co.in", staff: true };
const ASHA = { uid: U(2), email: "asha@x.in" };
const ANON = { role: "anon" };
const KEY = "0123456789abcdef0123456789abcdef";
const KEY2 = "fedcba9876543210fedcba9876543210";

await db.exec(`
create role anon; create role authenticated;
grant usage on schema public to anon, authenticated;
create schema auth; grant usage on schema auth to anon, authenticated;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create function public.is_crm_staff() returns boolean language sql stable as $$ select coalesce(current_setting('test.staff', true), '') = 'on' $$;
create function public.normalize_city(c text) returns text language sql immutable as $$
  select case lower(btrim(coalesce(c, ''))) when 'bangalore' then 'Bengaluru' when 'bengaluru' then 'Bengaluru' when 'mumbai' then 'Mumbai' when '' then null else initcap(btrim(c)) end $$;

create table public.crm_clients (id uuid primary key, user_id uuid unique, lead_type text not null default 'probable',
  interests text[] not null default '{}');
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid references public.crm_clients(id),
  actor_email text default '', type text default 'note', body text default '', meta jsonb default '{}', created_at timestamptz default now());
create table public.lead_intake (lead_key text primary key, crm_client_id uuid);
create function public.crm_lead_activate(p_client uuid, p_why text default '') returns void language sql security definer
  as $$ update public.crm_clients set lead_type = 'active' where id = p_client and lead_type <> 'active' $$;

create table public.deal_standard_rents (area text primary key, label text not null default '', r1 int, r2 int, r3 int, s2 int, s3 int);
insert into public.deal_standard_rents values ('', 'HSR', 33000, 59000, 75000, 65000, 95000), ('btm', 'BTM Layout', 22000, 38000, null, null, null),
  ('whitefield', 'Whitefield', null, null, null, 60000, null);

create table public.society_prospects (id uuid primary key default gen_random_uuid(), name text not null, lat numeric, lng numeric,
  city text not null default 'Bengaluru', hidden boolean not null default false, live boolean not null default false,
  amenities text[] not null default '{}', rents jsonb, road text, public_code text);
create function public.sp_listed(s public.society_prospects) returns boolean language sql immutable
  as $$ select not s.hidden and (s.live or cardinality(s.amenities) > 0 or coalesce(s.rents, '{}'::jsonb) <> '{}'::jsonb) $$;
insert into public.society_prospects (name, lat, lng, city, hidden, amenities, public_code) values
  ('Prestige Lakeside', 12.9611111, 77.7422222, 'Bengaluru', false, '{pool}', 'PLH123'),
  ('Small Block', 12.91, 77.64, 'Bengaluru', false, '{}', null),
  ('Some School', 12.92, 77.65, 'Bengaluru', true, '{}', null),
  ('No Pin', null, null, 'Bengaluru', false, '{}', null),
  ('Lodha World', 19.0, 72.8, 'Mumbai', false, '{gym}', 'LOD999');

insert into public.crm_clients (id, user_id) values ('${C(1)}', null), ('${C(2)}', '${U(2)}');
insert into public.lead_intake values ('${KEY}', '${C(1)}'), ('${KEY2}', null);
`);

await db.exec(SQL);
await db.exec(SQL); // re-runnable
check(true, "applies twice");

// Public read
const g0 = one(await as(ANON, "select public.rental_guide_get('Bangalore')"));
check(g0.city === "Bengaluru", "city name is normalised", JSON.stringify(g0));
check(JSON.stringify(g0.settings) === "{}", "no settings yet → {}");
check(g0.rents.length === 1 && g0.rents[0].area === "btm" && g0.rents[0].r2 === 38000, "rents: areas with a standard rent only (no everywhere row, no premium-only row)", JSON.stringify(g0.rents));

// Societies
const s = one(await as(ANON, "select public.rental_guide_societies('Bengaluru')"));
check(s.length === 2, "hidden, pinless and other-city societies left out", JSON.stringify(s));
check(s.find((x) => x[0] === "Prestige Lakeside")?.[3] === "PLH123", "a listed society carries its page code");
check(s.find((x) => x[0] === "Small Block")?.[3] === null, "an unlisted one is a name-only dot");
check(Number(s.find((x) => x[0] === "Prestige Lakeside")[1]) === 12.96111, "coordinates rounded to 5 places");
const sm = one(await as(ANON, "select public.rental_guide_societies('Mumbai')"));
check(sm.length === 1 && sm[0][3] === "LOD999", "another city's list is its own");

// Saving
const good = { roads: { "orr-sb-mh": { peak: 9, hours: [[8, 11], [17, 21]] } }, chokes: [{ id: "x", name: "Silk Board", lat: 12.9, lng: 77.6, delay: 9, hours: [[8, 11]] }], metro: { "blue-2a": { opens: "2027-09" } }, brokers: 1240, tips: { timing: { title: "T", body: "B" } } };
const anonSave = await as(ANON, `select public.crm_rental_guide_save('Bengaluru', '${JSON.stringify(good)}'::jsonb)`);
check(Boolean(anonSave.error), "anon cannot save");
const tenantSave = await as(ASHA, `select public.crm_rental_guide_save('Bengaluru', '${JSON.stringify(good)}'::jsonb)`);
check(/CRM staff only/.test(tenantSave.error?.message || ""), "a signed-in tenant cannot save", tenantSave.error?.message);
const saved = await as(STAFF, `select public.crm_rental_guide_save('bangalore', '${JSON.stringify(good)}'::jsonb)`);
check(!saved.error && one(saved).settings.brokers === 1240, "staff saves; the read comes back", saved.error?.message);
check((await rawOne("select updated_by from public.rental_guide_settings where city = 'Bengaluru'")) === "ops@moveazy.co.in", "who saved is kept");
const g1 = one(await as(ANON, "select public.rental_guide_get('Bengaluru')"));
check(g1.settings.roads["orr-sb-mh"].peak === 9 && g1.settings.metro["blue-2a"].opens === "2027-09", "public read sees the saved settings");
for (const [bad, why] of [
  [{ chokes: [{ name: "No spot", delay: 3 }] }, "map spot"],
  [{ chokes: [{ name: "", lat: 12, lng: 77, delay: 3 }] }, "needs a name"],
  [{ chokes: [{ name: "Long", lat: 12, lng: 77, delay: 90 }] }, "0–60 minutes"],
  [{ chokes: {} }, "must be a list"],
  [{ roads: [] }, "roads must be an object"],
  [{ brokers: "many" }, "must be a number"],
]) {
  const r = await as(STAFF, `select public.crm_rental_guide_save('Bengaluru', '${JSON.stringify(bad)}'::jsonb)`);
  check(new RegExp(why).test(r.error?.message || ""), `refuses: ${why}`, r.error?.message);
}
check((await rawOne("select (settings ->> 'brokers')::int from public.rental_guide_settings where city = 'Bengaluru'")) === 1240, "a refused save changes nothing");

// Send me flats
const plan = { summary: "HSR Layout, BTM Layout · 2 BHK · up to ₹40,000", areas: ["HSR Layout", "BTM Layout"], bhk: "2 BHK", budget: 40000, city: "Bengaluru", people: [{ label: "Me", office: "Manyata Tech Park", mode: "car", limit: 45 }] };
const sent = await as(ANON, `select public.rental_guide_send_flats('${KEY}', '${JSON.stringify(plan)}'::jsonb)`);
check(one(sent) === true, "a visitor with a lead sends their plan", sent.error?.message);
check((await rawOne(`select lead_type from public.crm_clients where id = '${C(1)}'`)) === "active", "their lead turns Active");
check((await rawOne(`select interests from public.crm_clients where id = '${C(1)}'`)).join() === "renting_guide", "the guide is noted as an interest");
const note = (await raw(`select body, meta from public.crm_activities where client_id = '${C(1)}'`))[0];
check(/^Rental guide — wants flats: HSR Layout, BTM Layout/.test(note?.body || ""), "the team reads the summary", note?.body);
check(note?.meta?.plan?.areas?.length === 2 && !("summary" in (note?.meta?.plan || {})), "the plan is kept in the note's meta");
await as(ANON, `select public.rental_guide_send_flats('${KEY}', '${JSON.stringify(plan)}'::jsonb)`);
check((await rawOne(`select interests from public.crm_clients where id = '${C(1)}'`)).length === 1, "the interest is added once");
check(one(await as(ANON, `select public.rental_guide_send_flats('${KEY2}', '{"summary":"x"}'::jsonb)`)) === false, "a lead not yet in the CRM → false, nothing written");
check(one(await as(ANON, `select public.rental_guide_send_flats('not-a-key', '{"summary":"x"}'::jsonb)`)) === false, "a bad key → false");
check(one(await as(ASHA, `select public.rental_guide_send_flats(null, '{"summary":"Koramangala"}'::jsonb)`)) === true, "a signed-in tenant is found by their account");
check((await rawOne(`select lead_type from public.crm_clients where id = '${C(2)}'`)) === "active", "…and turns Active");
const tooBig = await as(ANON, `select public.rental_guide_send_flats('${KEY}', jsonb_build_object('summary', repeat('x', 30000)))`);
check(Boolean(tooBig.error), "an oversized plan is refused");

// Grants
const grants = await raw(`select p.proname, has_function_privilege('anon', p.oid, 'execute') as anon_x
  from pg_proc p where p.proname in ('rental_guide_get', 'rental_guide_societies', 'crm_rental_guide_save', 'rental_guide_send_flats')`);
const g = Object.fromEntries(grants.map((r) => [r.proname, r.anon_x]));
check(g.rental_guide_get && g.rental_guide_societies && g.rental_guide_send_flats, "anon can read and send");
check(g.crm_rental_guide_save === false, "anon cannot even call the CRM save");
check((await as(ANON, "select * from public.rental_guide_settings")).error != null, "the settings table is not readable directly");

console.log(passed ? "\nALL PASSED" : "\nSOME FAILED");
process.exit(passed ? 0 : 1);
