/**
 * Apply sheet_numbers.sql (PGlite) and check who gets numbers: the named person
 * while on the team, only for sheet clients their row rules let them open;
 * nobody else, and never the public.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

const SQL = readFileSync(new URL("../sheet_numbers.sql", import.meta.url), "utf8");
let passed = true;
const check = (ok, why, extra = "") => { console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok ? "" : ` ${extra}`}`); if (!ok) passed = false; };
const AMAN = "amansolanki262@gmail.com";
const db = new PGlite();
await db.exec(`
create role anon; create role authenticated;
create table admin_roles (email text primary key);
create function pn_me() returns text language sql stable as $$ select lower(coalesce(current_setting('test.email', true), '')) $$;
create function pn_is_staff() returns boolean language sql stable security definer as $$ select exists (select 1 from admin_roles where lower(email) = pn_me()) $$;
create table crm_clients (id uuid primary key, phone text, city text);
create table crm_priority_clients (client_id uuid primary key);
alter table crm_clients enable row level security;
create policy r on crm_clients for select to authenticated using (city = 'Bengaluru');
grant select on crm_clients, crm_priority_clients to authenticated;
insert into admin_roles values ('AmanSolanki262@gmail.com'), ('staff@x.in');
insert into crm_clients values
  ('00000000-0000-0000-0000-000000000001', '+919880100001', 'Bengaluru'),
  ('00000000-0000-0000-0000-000000000002', '+919880100002', 'Mumbai'),
  ('00000000-0000-0000-0000-000000000003', '+919880100003', 'Bengaluru'),
  ('00000000-0000-0000-0000-000000000004', '', 'Bengaluru');
insert into crm_priority_clients values ('00000000-0000-0000-0000-000000000001'), ('00000000-0000-0000-0000-000000000002'), ('00000000-0000-0000-0000-000000000004');
`);
await db.exec(SQL);
await db.exec(SQL);
check(true, "applies, and re-applies");
const ask = async (email, role = "authenticated", sql = "select crm_sheet_numbers() r") => {
  await db.exec(`select set_config('test.email', '${email}', false); set role ${role}`);
  try { return (await db.query(sql)).rows[0]?.r; } catch (e) { return `refused: ${e.message}`; } finally { await db.exec("reset role"); }
};
const got = await ask("AmanSolanki262@gmail.com");
check(JSON.stringify(got) === '{"00000000-0000-0000-0000-000000000001":"+919880100001"}', "Aman: only sheet clients he can open, with a number", JSON.stringify(got));
check((await ask("staff@x.in")) === null, "other staff: nothing");
check((await ask("")) === null, "no email: nothing");
check(String(await ask(AMAN, "anon")).startsWith("refused"), "the public can't call it");
check(String(await ask(AMAN, "authenticated", "select email r from pn_sheet_viewers")).startsWith("refused"), "the list can't be read");
check(String(await ask("staff@x.in", "authenticated", "insert into pn_sheet_viewers values ('staff@x.in') returning email r")).startsWith("refused"), "nobody can add themselves");
await db.exec(`delete from admin_roles where lower(email) = '${AMAN}'`);
check((await ask(AMAN)) === null, "off the team: nothing");
console.log(passed ? "\nsheet_numbers: all checks passed" : "\nsheet_numbers: FAILED");
process.exit(passed ? 0 : 1);
