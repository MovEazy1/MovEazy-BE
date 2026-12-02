/**
 * Apply property_codes.sql (PGlite) over inventory + areas + the multi-city
 * glue, and check the human property code BLR-HSR-00142:
 *   • cities and areas get codes; the 7 Indian city codes seed right
 *   • existing flats are backfilled per city, in creation order, frozen
 *   • a new flat gets the next per-city serial from the DB trigger
 *   • an unregistered locality drops the area segment (BLR-00003)
 *   • editing a flat's area never re-codes it (frozen for life)
 *   • property_id_for() resolves both the old id and the new code
 *   • international: ISO-2 country prefix (AE-DXB-JLT-00001)
 *   • area_save sets/validates a code; duplicates are refused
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
const q = async (db, sql) => (await db.query(sql)).rows;
const val = async (db, sql) => Object.values((await q(db, sql))[0] ?? {})[0];
const U = (n) => `d1111111-0000-0000-0000-0000000000${String(n).padStart(2, "0")}`;
const SUPER = { uid: U(20), email: "boss@moveazy.co.in", staff: true, super: true };

const db = new PGlite();
await db.exec(PRELUDE);
await db.exec(file("inventory_schema.sql"));
// A baseline flat so areas.sql's "areas a live flat uses" tail is happy.
await db.exec(`select set_config('test.uid', '', false);
  insert into public.inventory (property_id, posted_by, area, rent, status, flat_type, city)
  values ('MZ-SEED', 'owner', 'HSR', 30000, 'published', '2 BHK', 'Bengaluru');`);
await db.exec(file("areas.sql"));

// ── multi-city glue (verbatim slices of multi_city.sql) ──────────────────────
await db.exec(`
create table if not exists public.cities (
  name text primary key, slug text not null unique, ncr boolean not null default false,
  sort int not null default 0, active boolean not null default true);
insert into public.cities (name, slug, ncr, sort) values
  ('Bengaluru','bangalore',false,10),('Mumbai','mumbai',false,20),('Hyderabad','hyderabad',false,30),
  ('Pune','pune',false,40),('Noida','noida',true,50),('Gurugram','gurugram',true,60),('Delhi','delhi',true,70)
on conflict (name) do nothing;
create or replace function public.normalize_city(p text) returns text language sql immutable as $$
  select case when s='' then ''
    when s in ('bengaluru','bangalore','blr','bengaluru urban','bangalore urban') then 'Bengaluru'
    when s in ('mumbai','bombay','navi mumbai','thane','mumbai suburban') then 'Mumbai'
    when s in ('hyderabad','secunderabad','hyd','cyberabad') then 'Hyderabad'
    when s in ('pune','pimpri','pimpri-chinchwad','pimpri chinchwad','chinchwad') then 'Pune'
    when s in ('noida','greater noida','gautam buddha nagar','noida extension') then 'Noida'
    when s in ('gurugram','gurgaon','ggn') then 'Gurugram'
    when s in ('delhi','new delhi','ncr delhi','national capital territory of delhi') then 'Delhi'
    else '' end
  from (select lower(regexp_replace(trim(coalesce(p,'')),'\\s+',' ','g')) as s) x; $$;
alter table public.areas add column if not exists city text not null default 'Bengaluru';
do $$ begin if not exists (select 1 from pg_constraint where conname='areas_city_fkey') then
  alter table public.areas add constraint areas_city_fkey foreign key (city) references public.cities (name) on update cascade;
end if; end $$;
drop index if exists public.areas_name_key;
create unique index if not exists areas_city_name_key on public.areas (city, lower(trim(name)));
create or replace function public.city_of_area(p_area text, p_hint text default '') returns text
language sql stable security definer set search_path = public as $$
  select coalesce(
    (select a.city from public.areas a where lower(trim(a.name))=lower(trim(coalesce(p_area,''))) and a.city=public.normalize_city(p_hint) limit 1),
    (select min(a.city) from public.areas a where lower(trim(a.name))=lower(trim(coalesce(p_area,''))) having count(distinct a.city)=1),
    ''); $$;
create or replace function public.inventory_city_fill() returns trigger language plpgsql security definer set search_path = public as $$
declare given text := public.normalize_city(new.city); by_area text := public.city_of_area(new.area, given);
begin new.city := coalesce(nullif(by_area,''), nullif(given,''), 'Bengaluru'); return new; end; $$;
drop trigger if exists inventory_city_fill on public.inventory;
create trigger inventory_city_fill before insert or update of city, area on public.inventory
  for each row execute function public.inventory_city_fill();
`);

// Fresh, deterministic test flats (drop the seed so serials are clean).
await db.exec(`delete from public.inventory where property_id = 'MZ-SEED';
  select set_config('test.uid', '', false);
  insert into public.inventory (property_id, posted_by, area, city, rent, status, flat_type, created_at) values
    ('MZ-A','owner','HSR','Bengaluru',30000,'published','2 BHK','2026-01-01 10:00'),
    ('MZ-B','owner','Koramangala','Bengaluru',22000,'published','1 BHK','2026-01-01 10:01'),
    ('MZ-C','owner','Somewhere New','Bengaluru',18000,'published','1 BHK','2026-01-01 10:02'),
    ('MZ-M','owner','Bandra','Mumbai',45000,'published','2 BHK','2026-01-01 10:03');`);

// ── apply the migration (twice: it must be safe to re-run) ───────────────────
await db.exec(file("property_codes.sql"));
await db.exec(file("property_codes.sql"));
check(true, "property_codes.sql applies, and re-applies over itself");

console.log("\ncities and areas");
check((await val(db, "select code from public.cities where name='Bengaluru'")) === "BLR"
  && (await val(db, "select code from public.cities where name='Gurugram'")) === "GGN"
  && (await val(db, "select code from public.cities where name='Pune'")) === "PUN", "city codes seed (BLR, GGN, PUN)");
check((await val(db, "select count(*)::int from public.cities where coalesce(code,'')=''")) === 0, "every city has a code");
check((await val(db, "select country from public.cities where name='Mumbai'")) === "IN", "cities default to country IN");
check((await val(db, "select code from public.areas where lower(name)='hsr' and city='Bengaluru'")) === "HSR"
  && (await val(db, "select code from public.areas where lower(name)='hsr extension' and city='Bengaluru'")) === "HSX", "area codes seed (HSR, HSX)");
check((await val(db, "select count(*)::int from public.areas where coalesce(code,'')=''")) === 0, "every area has a code");
check((await val(db, "select count(*)::int from (select city, upper(code) c, count(*) n from public.areas group by 1,2 having count(*)>1) d")) === 0, "area codes are unique within a city");

console.log("\nbackfill (existing flats, per city, creation order, frozen)");
const codes = Object.fromEntries((await q(db, "select property_id, code from public.inventory")).map((r) => [r.property_id, r.code]));
check(codes["MZ-A"] === "BLR-HSR-00001", "first Bengaluru flat → BLR-HSR-00001", codes["MZ-A"]);
check(codes["MZ-B"] === "BLR-KOR-00002", "second Bengaluru flat → BLR-KOR-00002", codes["MZ-B"]);
check(codes["MZ-C"] === "BLR-00003", "unregistered locality drops the area segment → BLR-00003", codes["MZ-C"]);
check(codes["MZ-M"] === "MUM-00001", "Mumbai has its own counter → MUM-00001", codes["MZ-M"]);
check((await val(db, "select next_serial from public.city_code_counters where city='Bengaluru'")) == 3
  && (await val(db, "select next_serial from public.city_code_counters where city='Mumbai'")) == 1, "counters sit at the highest serial used");

console.log("\nnew flats (DB allocates the next serial on insert)");
await db.exec(`select set_config('test.uid', '', false);
  insert into public.inventory (property_id, posted_by, area, city, rent, status, flat_type) values
    ('MZ-A2','owner','HSR','Bengaluru',31000,'published','2 BHK'),
    ('MZ-C2','owner','Nowhere Ville','Bengaluru',17000,'published','1 BHK'),
    ('MZ-M2','owner','Powai','Mumbai',50000,'published','2 BHK');`);
const nc = Object.fromEntries((await q(db, "select property_id, code from public.inventory where property_id in ('MZ-A2','MZ-C2','MZ-M2')")).map((r) => [r.property_id, r.code]));
check(nc["MZ-A2"] === "BLR-HSR-00004", "next Bengaluru flat continues → BLR-HSR-00004", nc["MZ-A2"]);
check(nc["MZ-C2"] === "BLR-00005", "next Bengaluru flat (no area) → BLR-00005", nc["MZ-C2"]);
check(nc["MZ-M2"] === "MUM-00002", "next Mumbai flat → MUM-00002", nc["MZ-M2"]);

console.log("\nfrozen for life");
await db.exec(`update public.inventory set area='Koramangala' where property_id='MZ-A';`);
check((await val(db, "select code from public.inventory where property_id='MZ-A'")) === "BLR-HSR-00001", "editing the area does NOT re-code the flat");

console.log("\nURL resolution (old id or new code)");
check((await val(db, "select public.property_id_for('BLR-HSR-00001')")) === "MZ-A", "a code resolves to its property_id");
check((await val(db, "select public.property_id_for('MZ-A')")) === "MZ-A", "an old property_id still resolves to itself");
check((await val(db, "select public.property_id_for('blr-hsr-00001')")) === "MZ-A", "code resolution is case-insensitive");
check((await val(db, "select public.property_id_for('nope-00000')")) == null, "an unknown ref resolves to nothing");

console.log("\npublic read grant (the app reads + filters code as anon)");
let r = await as(db, { role: "anon" }, "select code from public.inventory where property_id='MZ-A'");
check(!r.error && r.rows?.[0]?.code === "BLR-HSR-00001", "anon can SELECT inventory.code", r.error?.message || r.rows?.[0]?.code);
r = await as(db, { role: "anon" }, "select property_id from public.inventory where upper(code)=upper('BLR-HSR-00001')");
check(!r.error && r.rows?.[0]?.property_id === "MZ-A", "anon can filter by code (look up a shared link)", r.error?.message || r.rows?.[0]?.property_id);

console.log("\nunique code");
r = await as(db, SUPER, `insert into public.inventory (property_id, posted_by, area, city, rent, status, flat_type, code) values ('MZ-DUP','owner','HSR','Bengaluru',1,'published','1 BHK','BLR-HSR-00001')`);
check(r.error && r.error.code === "23505", "two flats can't share a code", r.error?.code);

console.log("\ninternational (ISO-2 country prefix)");
await db.exec(`insert into public.cities (name, slug, ncr, sort) values ('Dubai','dubai',false,80) on conflict do nothing;
  update public.cities set code='DXB', country='AE' where name='Dubai';
  insert into public.areas (city, name, code, sort) values ('Dubai','JLT','JLT',10);
  select set_config('test.uid','',false);
  insert into public.inventory (property_id, posted_by, area, city, rent, status, flat_type) values ('MZ-DXB','owner','JLT','Dubai',9000,'published','2 BHK');`);
check((await val(db, "select code from public.inventory where property_id='MZ-DXB'")) === "AE-DXB-JLT-00001", "non-India city gets the country prefix → AE-DXB-JLT-00001", await val(db, "select code from public.inventory where property_id='MZ-DXB'"));

console.log("\narea_save with a code");
r = await as(db, SUPER, `select public.area_save('{"city":"Bengaluru","name":"Whitefield Annex","code":"WFA"}')`);
check(!r.error && one(r)?.code === "WFA", "super admin can set an area code", r.error?.message);
r = await as(db, SUPER, `select public.area_save('{"city":"Bengaluru","name":"Another Place","code":"HSR"}')`);
check(r.error && /already used/.test(r.error.message), "a duplicate code in the same city is refused", r.error?.message);
r = await as(db, SUPER, `select public.area_save('{"city":"Pune","name":"Baner"}')`);
check(!r.error && /^[A-Z]{1,4}$/.test(one(r)?.code || ""), "a new area without a code gets one auto-suggested", one(r)?.code);

console.log(`\n${passed ? "ALL PASSED" : "SOME FAILED"}`);
process.exit(passed ? 0 : 1);
