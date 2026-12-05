/**
 * Apply rental_guide_areas.sql (PGlite) over stand-ins for the CRM, lead,
 * inventory, society, deal and reaction tables, and check: the seeded area
 * profiles and their live society counts, CRM area edits and their checks,
 * the seeded rents + maintenance, the visitor's profile (levels → preset,
 * edits, totals of 100), and learning from every source — deal likes,
 * shortlist likes/dislikes, app reactions, visit feedback reasons — once per
 * signal, keeping must-haves ≥ 5 and the total at 100. Run twice to prove
 * it is re-runnable.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => {
  console.error(`\nFAILED TO APPLY: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`);
  process.exit(1);
});
const SQL = readFileSync(new URL("../rental_guide_areas.sql", import.meta.url), "utf8");
const PICKS = readFileSync(new URL("../rental_guide_picks.sql", import.meta.url), "utf8");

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
const sum = (w) => Object.values(w || {}).reduce((s, v) => s + Number(v), 0);

const U = (n) => `a1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const C = (n) => `c1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const STAFF = { uid: U(1), email: "ops@moveazy.co.in", staff: true };
const ASHA = { uid: U(2), email: "asha@x.in" };
const ANON = { role: "anon" };
const K1 = "0123456789abcdef0123456789abcdef";
const K2 = "fedcba9876543210fedcba9876543210";
const K3 = "11112222333344445555666677778888";

await db.exec(`
create role anon; create role authenticated;
grant usage on schema public to anon, authenticated;
create schema auth; grant usage on schema auth to anon, authenticated;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create function public.is_crm_staff() returns boolean language sql stable as $$ select coalesce(current_setting('test.staff', true), '') = 'on' $$;
create function public.normalize_city(c text) returns text language sql immutable as $$
  select case lower(btrim(coalesce(c, ''))) when 'bangalore' then 'Bengaluru' when 'bengaluru' then 'Bengaluru' when '' then null else initcap(btrim(c)) end $$;
create function public.crm_deal_guard() returns text language plpgsql stable as $$
begin if not public.is_crm_staff() then raise exception 'Needs permission to edit properties.' using errcode = '42501'; end if;
return current_setting('test.email', true); end $$;

create table public.crm_clients (id uuid primary key, user_id uuid unique, name text default '');
create table public.lead_intake (lead_key text primary key, crm_client_id uuid);
create table public.rental_guide_settings (city text primary key, settings jsonb not null default '{}');
create table public.deal_standard_rents (area text primary key, label text not null default '', r1 int, r2 int, r3 int, s2 int, s3 int,
  updated_at timestamptz not null default now(), updated_by text not null default '');
insert into public.deal_standard_rents (area, label, r1, r2, r3, s2, s3) values ('', 'HSR', 33000, 59000, 75000, 65000, 95000);
create function public.crm_deal_standards() returns jsonb language sql stable security definer as $$
  select coalesce(jsonb_agg(to_jsonb(d) order by d.area <> '', d.area), '[]') from public.deal_standard_rents d $$;
create table public.society_prospects (id serial primary key, name text, lat numeric, lng numeric, city text default 'Bengaluru', hidden boolean default false);
create table public.inventory (property_id text primary key, city text default 'Bengaluru', area text default '', latitude numeric, longitude numeric,
  rent numeric default 0, flat_type text default '', furnishing text default '', amenities text[] default '{}', house_rules text[] default '{}', area_sqft numeric);
create table public.deal_events (id serial primary key, lead_key text not null, client_id uuid, deal text default 'steal', deal_key date default current_date,
  property_id text, kind text not null, at timestamptz default now());
create table public.crm_shortlists (id serial primary key, client_id uuid not null, property_id text not null, status text not null default 'shortlisted', unique (client_id, property_id));
create table public.listing_reactions (user_id uuid not null, property_id text not null, reaction text not null, primary key (user_id, property_id));
create table public.building_tenant_tracks (id serial primary key, phone text, property_ids text[] default '{}', liked text default '', reasons text[] default '{}', client_id uuid);

insert into public.crm_clients (id, user_id) values ('${C(1)}', null), ('${C(2)}', '${U(2)}'), ('${C(3)}', null);
insert into public.lead_intake values ('${K2}', '${C(1)}');
-- 20 societies around HSR, one hidden, one in Mumbai
insert into public.society_prospects (name, lat, lng) select 'S' || g, 12.9116 + g * 0.0005, 77.6389 from generate_series(1, 20) g;
update public.society_prospects set hidden = true where name = 'S1';
insert into public.society_prospects (name, lat, lng, city) values ('Far', 19.0, 72.8, 'Mumbai');
-- A big furnished HSR flat with amenities; a small bare one in Panathur
insert into public.inventory values
  ('BIG', 'Bengaluru', 'HSR Layout', 12.9120, 77.6390, 70000, '3 BHK', 'Fully furnished', '{Gated Society,Gym,Swimming Pool,Power Backup,Covered Parking,Balcony,Good Sunlight,Modular Kitchen}', '{}', 1900),
  ('SMALL', 'Bengaluru', 'Panathur', 12.9310, 77.7130, 30000, '2 BHK', 'Unfurnished', '{}', '{No pets}', 700);
`);

await db.exec(SQL);
await db.exec(SQL);
await db.exec(PICKS); // the top-3 patch applies cleanly over it (same function text)
check(true, "applies twice");

// Areas
const areas = one(await as(ANON, "select public.rental_guide_areas('Bangalore')"));
check(Array.isArray(areas) && areas.length >= 40, "the Bengaluru areas are seeded", String(areas?.length));
const hsr = areas.find((a) => a.key === "hsr");
check(hsr?.label === "HSR Layout" && hsr.scores.cafes >= 4 && hsr.alternatives.includes("silver"), "HSR has its scores and alternatives", JSON.stringify(hsr));
check(hsr?.scores.society === 2 && areas.find((a) => a.key === "silver")?.scores.society === 5, "gated-society scores: few in HSR, plenty on Silver County Road");
check(hsr?.societies === 19, "live society count: hidden and other-city ones left out", String(hsr?.societies));
check(/Silver County Road/.test(hsr?.notes || ""), "HSR's note points to the gated-society alternatives");
check(areas.some((a) => a.key === "kasavanahalli") && areas.some((a) => a.key === "silver"), "Kasavanahalli and Silver County Road are areas");

const anonSave = await as(ANON, `select public.crm_guide_area_save('Bengaluru', 'hsr', '{"notes":"x"}')`);
check(Boolean(anonSave.error), "anon cannot edit an area");
const edit = await as(STAFF, `select public.crm_guide_area_save('Bengaluru', 'hsr', '{"scores":{"traffic":2},"tags":["Cafes everywhere","  "],"alternatives":["silver","Bad Key!"],"notes":"Team note"}')`);
const hsr2 = one(edit)?.find?.((a) => a.key === "hsr");
check(!edit.error && hsr2?.scores.traffic === 2 && hsr2.scores.cafes >= 4, "staff change one score; the others stay", edit.error?.message);
check(hsr2?.tags.length === 1 && hsr2.alternatives.join() === "silver" && hsr2.notes === "Team note", "tags and alternatives are cleaned");
for (const [bad, why] of [
  [`'hsr', '{"scores":{"traffic":9}}'`, "1 to 5"],
  [`'hsr', '{"scores":{"vibes":3}}'`, "Unknown score"],
  [`'newplace', '{"label":"New Place"}'`, "needs a name and a map spot"],
  [`'Bad Key!', '{"label":"x"}'`, "short key"],
]) {
  const r = await as(STAFF, `select public.crm_guide_area_save('Bengaluru', ${bad})`);
  check(new RegExp(why).test(r.error?.message || ""), `refuses: ${why}`, r.error?.message);
}
const added = await as(STAFF, `select public.crm_guide_area_save('Bengaluru', 'new-place', '{"label":"New Place","lat":12.95,"lng":77.6}')`);
check(one(added)?.some?.((a) => a.key === "new-place"), "staff can add an area with a spot");
const reseed = await raw("select count(*)::int n from public.guide_area_profiles where key = 'hsr' and notes = 'Team note'");
await db.exec(SQL);
check((await rawOne("select notes from public.guide_area_profiles where key = 'hsr'")) === "Team note" && reseed[0].n === 1, "re-running never overwrites the team's edits");

// Rents
const rents = Object.fromEntries((await raw("select area, r3, s3 from public.deal_standard_rents")).map((r) => [r.area, r]));
check(rents.hsr?.r3 === 80000 && rents["silver county"]?.s3 === 70000 && rents["hosa road"]?.s3 === 60000, "the team's example rents are seeded", JSON.stringify(rents));
const m = await as(STAFF, `select public.crm_deal_standard_save('{"area":"silver county","label":"Silver County Road","s3":"70000","maintenance":"6500"}')`);
check(!m.error, "maintenance saves", m.error?.message);
const badM = await as(STAFF, `select public.crm_deal_standard_save('{"area":"silver county","maintenance":"lots"}')`);
check(/Maintenance is whole rupees/.test(badM.error?.message || ""), "maintenance must be rupees");
const get = one(await as(ANON, "select public.rental_guide_get('Bengaluru')"));
const sc = get.rents.find((r) => r.area === "silver county");
check(sc?.s3 === 70000 && sc?.maintenance === 6500, "the guide reads society rents and maintenance", JSON.stringify(sc));

// The visitor's profile
const levels = { commute: 3, budget: 2, society: 3, safety: 2, cafes: 1, walk: 1, traffic: 1, quiet: 1, green: 1, metro: 0, schools: 0, light: 2, space: 1, looks: 1, furnished: 1, utilities: 2, parking: 1, balcony: 1, pets: 0 };
const preset = { commute: 18, budget: 9, society: 18, safety: 9, cafes: 3, walk: 3, traffic: 3, quiet: 3, green: 3, metro: 0, schools: 0, light: 9, space: 3, looks: 3, furnished: 3, utilities: 9, parking: 1, balcony: 3, pets: 0 };
check(sum(preset) === 100, "test preset adds to 100");
const bad1 = await as(ANON, `select public.guide_profile_save('nope', '{}')`);
check(/invalid lead key/.test(bad1.error?.message || ""), "a bad key is refused");
const bad2 = await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ weights: { ...preset, commute: 50 } })}')`);
check(/add up to 100/.test(bad2.error?.message || ""), "weights must add up to 100");
const bad3 = await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ levels: { ...levels, vibes: 2 } })}')`);
check(/Bad level/.test(bad3.error?.message || ""), "unknown factors are refused");
const plan = { group: "solo", bhk: "3 BHK", budget: 75000, people: [{ label: "Me", lat: 12.93, lng: 77.69, mode: "car", limit: 45 }] };
const saved = one(await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ city: "Bangalore", levels, preset, weights: preset, plan, results: [{ key: "hsr", score: 80 }] })}')`));
check(saved?.weights?.commute === 18 && saved.preset.society === 18 && saved.plan.budget === 75000, "levels make the preset and the weights", JSON.stringify(saved));
const edited = { ...preset, commute: 28, budget: 0, metro: 0, society: 17 };
check(sum(edited) === 100, "edited test weights add to 100");
const s2 = one(await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ weights: edited })}')`));
check(s2.weights.commute === 28 && s2.preset.commute === 18 && s2.history[0]?.kind === "edited", "edited weights are kept, the preset stays, the edit is noted", JSON.stringify(s2.history));
const reordered = { ...preset, commute: 9, budget: 18 };
const s3 = one(await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ levels, preset: reordered, weights: reordered })}')`));
check(s3.preset.budget === 18 && s3.weights.budget === 18 && s3.history[0]?.kind === "preset", "same levels with a new preset (top 3 reordered) are new answers", JSON.stringify(s3.history[0]));
const badPre = await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ preset: { ...preset, commute: 60 } })}')`);
check(/preset must add up to 100/.test(badPre.error?.message || ""), "a preset must add up to 100");
const s4 = one(await as(ANON, `select public.guide_profile_save('${K1}', '${JSON.stringify({ levels, preset: reordered, weights: edited })}')`));
check(s4.weights.commute === 28 && s4.preset.budget === 18 && s4.history[0]?.kind === "edited", "the same preset with edited weights is an edit", JSON.stringify(s4.history[0]));

// Learning: a deal like (by lead key)
await raw(`insert into public.deal_events (lead_key, kind, property_id) values ('${K1}', 'like', 'BIG')`);
const afterLike = one(await as(ANON, `select public.guide_profile_get('${K1}')`));
check(afterLike.learned === 1 && sum(afterLike.weights) === 100, "a like moves the weights; still 100", JSON.stringify(afterLike.weights));
check(afterLike.history[0]?.kind === "learned" && afterLike.history[0]?.reaction === "like", "the move is in the history");
const movedTotal = Object.keys(edited).reduce((s, k) => s + Math.abs(afterLike.weights[k] - edited[k]), 0);
check(movedTotal > 0 && movedTotal <= 12, "a single reaction moves only a few points", String(movedTotal));
await raw(`insert into public.deal_events (lead_key, kind, property_id) values ('${K1}', 'like', 'BIG')`);
check((await rawOne(`select learned from public.guide_profiles where lead_key = '${K1}'`)) === 1, "the same like counts once");
await raw(`insert into public.deal_events (lead_key, kind, property_id) values ('${K1}', 'like', 'NOPE')`);
check((await rawOne(`select count(*)::int from public.deal_events`)) === 3, "a like on an unknown flat still records (learning never blocks it)");

// Visit feedback with reasons → that factor gains
await raw(`update public.guide_profiles set client_id = '${C(3)}' where lead_key = '${K1}'`);
const spaceBefore = Number(await rawOne(`select (weights ->> 'space')::int from public.guide_profiles where lead_key = '${K1}'`));
await raw(`insert into public.building_tenant_tracks (phone, property_ids, liked, reasons, client_id) values ('9876543210', '{SMALL}', 'disliked', '{size_small}', '${C(3)}')`);
const spaceAfter = Number(await rawOne(`select (weights ->> 'space')::int from public.guide_profiles where lead_key = '${K1}'`));
check(spaceAfter > spaceBefore, "'Size is small' adds weight to spaciousness", `${spaceBefore} → ${spaceAfter}`);
check((await rawOne(`select history -> 0 ->> 'source' from public.guide_profiles where lead_key = '${K1}'`)) === "visit", "the source is noted");

// Must-haves never drop below 5
await raw(`update public.guide_profiles set levels = levels || '{"pets":3}', weights = weights || '{"pets":5}' where lead_key = '${K1}'`);
await raw(`update public.guide_profiles set weights = public.guide_round100(weights) where lead_key = '${K1}'`);
await raw(`insert into public.crm_shortlists (client_id, property_id, status) values ('${C(3)}', 'BIG', 'liked')`);
const pets = Number(await rawOne(`select (weights ->> 'pets')::int from public.guide_profiles where lead_key = '${K1}'`));
check(pets >= 5, "a must-have keeps at least 5", String(pets));

// Shortlist dislike for a client known only through lead_intake
await raw(`insert into public.guide_profiles (lead_key, levels, preset, weights) values ('${K2}', '{}', public.guide_default_weights(), public.guide_default_weights())`);
await raw(`insert into public.crm_shortlists (client_id, property_id, status) values ('${C(1)}', 'SMALL', 'shortlisted')`);
check((await rawOne(`select learned from public.guide_profiles where lead_key = '${K2}'`)) === 0, "shortlisting alone teaches nothing");
await raw(`update public.crm_shortlists set status = 'disliked' where client_id = '${C(1)}' and property_id = 'SMALL'`);
check((await rawOne(`select learned from public.guide_profiles where lead_key = '${K2}'`)) === 1, "a dislike reaches the profile through the client's lead key");
check((await rawOne(`select client_id::text from public.guide_profiles where lead_key = '${K2}'`)) === C(1), "…and links the profile to the client");

// App reaction from an account with no profile yet → one is made
await raw(`insert into public.listing_reactions (user_id, property_id, reaction) values ('${U(2)}', 'BIG', 'like')`);
const made = (await raw(`select source, learned, client_id::text cid from public.guide_profiles where client_id = '${C(2)}'`))[0];
check(made?.source === "learned" && made.learned === 1, "a client without a profile gets one that starts learning", JSON.stringify(made));

// CRM reads
const crm1 = await as(ASHA, `select public.crm_guide_profile('${C(1)}')`);
check(/CRM staff only/.test(crm1.error?.message || ""), "a tenant cannot read guide profiles");
const crm2 = one(await as(STAFF, `select public.crm_guide_profile('${C(1)}')`));
check(crm2?.learned === 1 && Array.isArray(crm2.history), "staff read a client's profile with its history");
const many = one(await as(STAFF, `select public.crm_guide_profiles(array['${C(1)}', '${C(2)}', '${C(3)}']::uuid[])`));
check(many?.length === 3 && many.every((x) => sum(x.weights) === 100), "staff read many clients' weights at once", JSON.stringify(many?.map((x) => x.client_id)));

// Grants
const g = Object.fromEntries((await raw(`select p.proname, has_function_privilege('anon', p.oid, 'execute') a from pg_proc p
  where p.proname in ('rental_guide_areas','crm_guide_area_save','guide_profile_save','guide_profile_get','crm_guide_profile','crm_guide_profiles','guide_learn','guide_flat_scores','guide_profile_for')`)).map((r) => [r.proname, r.a]));
check(g.rental_guide_areas && g.guide_profile_save && g.guide_profile_get, "anon can read areas and save/read their own profile");
check(!g.crm_guide_area_save && !g.crm_guide_profile && !g.crm_guide_profiles && !g.guide_learn && !g.guide_flat_scores && !g.guide_profile_for, "anon cannot call the CRM or internal functions", JSON.stringify(g));
check((await as(ANON, "select * from public.guide_profiles")).error != null, "profiles are not readable directly");

console.log(passed ? "\nALL PASSED" : "\nSOME FAILED");
process.exit(passed ? 0 : 1);
