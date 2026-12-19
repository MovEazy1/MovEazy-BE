/** Apply property_codes_everywhere.sql (PGlite): codes by id, a code typed on a close, linking a flat by code. */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

const file = (n) => readFileSync(new URL(`../${n}`, import.meta.url), "utf8");
const codes = file("property_codes.sql");
const resolver = codes.slice(codes.indexOf("create or replace function public.property_id_for"), codes.indexOf("grant execute on function public.property_id_for"));
let passed = true;
const check = (ok, why, extra = "") => { console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok ? "" : ` — ${extra}`}`); if (!ok) passed = false; };

const db = new PGlite();
const O = "d1111111-0000-0000-0000-000000000001";
await db.exec(`
create role anon; create role authenticated;
create schema auth;
create function auth.jwt() returns jsonb language sql as $$ select '{"email":"Boss@x.in"}'::jsonb $$;
create function public.has_admin_scope(s text) returns boolean language sql as $$ select coalesce(current_setting('test.ok', true), '') = 'on' $$;
create table public.inventory (property_id text primary key, code text, phone text default 'secret');
create table public.crm_clients (id int primary key, status text, closed_property_id text);
create table public.owner_accounts (user_id uuid primary key);
create table public.owner_property_links (property_id text primary key, owner_id uuid, linked_by text, linked_at timestamptz default now());
insert into public.inventory values ('MZ-AAA111', 'BLR-HSR-00001'), ('MZ-BBB222', 'MUM-00001'), ('MZ-CCC333', null);
insert into public.owner_accounts values ('${O}');
insert into public.crm_clients values (1, 'closed_by_us', 'blr-hsr-00001 '), (2, 'closed_by_us', '2 BHK'), (3, 'closed_by_us', 'MZ-BBB222'), (4, 'fresh', null);
${resolver}`);
const SQL = file("property_codes_everywhere.sql");
await db.exec(SQL);
await db.exec(SQL);
check(true, "applies, and re-applies");
const closed = async (id) => (await db.query(`select closed_property_id v from public.crm_clients where id = ${id}`)).rows[0].v;

check((await closed(1)) === "MZ-AAA111", "a deal already closed with a code now points at the flat", await closed(1));
check((await closed(2)) === "2 BHK" && (await closed(3)) === "MZ-BBB222" && (await closed(4)) === null, "other closes are untouched");
await db.exec("update public.crm_clients set closed_property_id = 'MUM-00001' where id = 4");
check((await closed(4)) === "MZ-BBB222", "a code typed on Mark closed is saved as the property_id", await closed(4));
await db.exec("insert into public.crm_clients values (5, 'closed_by_us', 'mz-aaa111'), (6, 'closed_by_us', 'BLR-XXX-99999')");
check((await closed(5)) === "MZ-AAA111", "a lower-case id is tidied");
check((await closed(6)) === "BLR-XXX-99999", "an unknown code stays as typed");

await db.exec("set role anon");
const rows = (await db.query("select * from public.property_codes_for(array['MZ-AAA111','MZ-CCC333','NOPE'])")).rows;
check(JSON.stringify(rows) === JSON.stringify([{ property_id: "MZ-AAA111", code: "BLR-HSR-00001" }]), "codes by id: only the id and the code, signed out too", JSON.stringify(rows));
const none = (await db.query("select * from public.property_codes_for(null)")).rows;
check(none.length === 0, "no ids, no rows");
await db.exec("reset role");

const link = async (ref) => { try { await db.query("select public.owner_admin_link_property($1, $2)", [ref, O]); return ""; } catch (e) { return e.code; } };
check((await link("BLR-HSR-00001")) === "42501", "linking still needs the scope");
await db.exec("select set_config('test.ok', 'on', false)");
check((await link("blr-hsr-00001")) === "" && (await link("MZ-BBB222")) === "", "a flat links by code or by id");
check((await link("BLR-NOPE-1")) === "22023", "an unknown flat is refused");
const linked = (await db.query("select string_agg(property_id, ',' order by property_id) v from public.owner_property_links")).rows[0].v;
check(linked === "MZ-AAA111,MZ-BBB222", "links are stored by property_id", linked);

console.log(passed ? "\nALL PASSED" : "\nFAILED");
process.exit(passed ? 0 : 1);
