/**
 * Apply crm_property_internal.sql and crm_broker_chain.sql (PGlite) over a
 * stand-in CRM and check the broker chain, a deal's split, payouts and who may
 * do what. Re-running the file is safe.
 */
import { PGlite } from "@electric-sql/pglite";
import { readFileSync } from "node:fs";

process.on("unhandledRejection", (e) => { console.error(`\nFAILED: ${e?.message}${e?.where ? `\n  at ${e.where}` : ""}`); process.exit(1); });
const read = (f) => readFileSync(new URL(`../${f}`, import.meta.url), "utf8");
const cut = (src, start) => { const at = src.indexOf(start); return src.slice(at, src.indexOf("$$;", at) + 3); };
const SQL = read("crm_broker_chain.sql");
let passed = true;
const check = (ok, why, extra = "") => { console.log(`  ${ok ? "ok    " : "FAIL  "} ${why}${ok ? "" : ` — ${JSON.stringify(extra)}`}`); if (!ok) passed = false; };

const db = new PGlite();
await db.exec(`
create role anon; create role authenticated;
create schema auth; grant usage on schema auth to anon, authenticated;
create function auth.jwt() returns jsonb language sql stable as $$ select jsonb_build_object('email', current_setting('test.email', true)) $$;
create function public.is_super_admin() returns boolean language sql stable as $$ select coalesce(current_setting('test.email', true), '') = 'boss@m' $$;
create function public.is_crm_staff() returns boolean language sql stable as $$ select coalesce(current_setting('test.staff', true), '') = 'on' $$;
create function public.has_admin_scope(s text) returns boolean language sql stable
  as $$ select public.is_super_admin() or s = any(string_to_array(coalesce(current_setting('test.scopes', true), ''), ',')) $$;
create function public.crm_city_ok(c text) returns boolean language sql stable
  as $$ select coalesce(current_setting('test.city', true), '') in ('', c) $$;
${cut(read("lead_intake.sql"), "create or replace function public.normalize_mobile")}
create table public.inventory (property_id text primary key, code text);
create table public.crm_clients (id uuid primary key default gen_random_uuid(), name text default '', status text default 'fresh', city text default 'Bengaluru',
  assigned_to text default '', closed_property_id text, brokerage_amount numeric, payment_status text not null default 'none', updated_at timestamptz default now());
create table public.crm_activities (id uuid primary key default gen_random_uuid(), client_id uuid, actor_email text, type text, body text, meta jsonb);
create function public.crm_client_is_priority(p uuid) returns boolean language sql stable as $$ select false $$;
create function public.crm_exec_client_ids() returns setof uuid language sql stable security definer
  as $$ select id from public.crm_clients where current_setting('test.email', true) = 'exec@m' and assigned_to = 'exec@m' $$;
alter table public.crm_clients enable row level security;
create policy r on public.crm_clients for select to authenticated using (public.has_admin_scope('crm.clients.read.all'));
grant select on public.crm_clients to authenticated;
`);
await db.exec(read("crm_property_internal.sql"));
const rows = async (q, p = []) => (await db.query(q, p)).rows;
const val = async (q, p = []) => Object.values((await rows(q, p))[0] ?? {})[0];
const as = async (email, { staff = "on", scopes = "", city = "" } = {}) => {
  for (const [k, v] of Object.entries({ email, staff, scopes, city })) await db.query(`select set_config('test.${k}', $1, false)`, [v]);
};
const ALL = { scopes: "crm.properties.write,crm.clients.write,crm.clients.read.all" };
const fails = async (fn) => { try { await fn(); return ""; } catch (e) { return e.message; } };

await db.exec(`insert into public.inventory values ('MZ-1','BLR-HSR-00001'),('MZ-2',null),('MZ-OLD',null);
insert into public.crm_brokers (name, phone) values ('A','9800000001'),('B','9800000002'),('C','9800000003'),('D','9800000004'),('E','9800000005');`);
const id = Object.fromEntries((await rows("select name, id from public.crm_brokers")).map((r) => [r.name, r.id]));
await db.query("insert into public.inventory_private (property_id, source, broker_id) values ('MZ-OLD','broker',$1)", [id.E]);
await db.exec(SQL);
await db.exec(SQL);

const chain = (pid) => rows("select position, b.name, share_pct::float pct from public.inventory_brokers x join public.crm_brokers b on b.id = x.broker_id where property_id = $1 order by position", [pid]);
const saveChain = (pid, list) => db.query("select public.crm_flat_brokers_save($1, $2::jsonb)", [pid, JSON.stringify(list)]);

console.log("chain");
let c = await chain("MZ-OLD");
check(c.length === 1 && c[0].name === "E" && c[0].pct === 50, "an older flat's broker becomes Broker 1 at 50%", c);
await as("asha@m", ALL);
await saveChain("MZ-1", [{ broker_id: id.A }, { broker_id: id.B }]);
c = await chain("MZ-1");
check(c.map((x) => x.name + x.pct).join() === "A30,B40", "two brokers default to 30 and 40", c);
check(await val("select broker_id from public.inventory_private where property_id='MZ-1'") === id.A, "Broker 1 is the flat's broker");
await saveChain("MZ-1", [{ broker_id: id.B, pct: 35 }, { broker_id: id.A, pct: 25 }, { broker_id: id.C, pct: 20 }]);
c = await chain("MZ-1");
check(c.map((x) => x.name + x.pct).join() === "B35,A25,C20", "reordered, with own percentages", c);
await db.query("update public.inventory_private set broker_id = $1, poc_name = 'x' where property_id = 'MZ-1'", [id.B]);
check((await chain("MZ-1")).length === 3, "saving the same Broker 1 keeps the chain");
check(/up to 4/.test(await fails(() => saveChain("MZ-1", Object.values(id).map((b) => ({ broker_id: b, pct: 1 }))))), "five refused");
check(/more than 100%/.test(await fails(() => saveChain("MZ-1", [{ broker_id: id.A, pct: 60 }, { broker_id: id.B, pct: 41 }]))), "over 100% refused");
check(/unique|duplicate/.test(await fails(() => saveChain("MZ-1", [{ broker_id: id.A, pct: 10 }, { broker_id: id.A, pct: 10 }]))), "same broker twice refused");
check((await chain("MZ-1")).length === 3, "a refused save leaves the chain");
await db.query("update public.inventory_private set broker_id = $1 where property_id = 'MZ-1'", [id.D]);
c = await chain("MZ-1");
check(c.length === 1 && c[0].name === "D", "a new Broker 1 on its own starts the chain again", c);
await saveChain("MZ-1", []);
check((await chain("MZ-1")).length === 0 && await val("select broker_id from public.inventory_private where property_id='MZ-1'") === null, "cleared");
await as("viewer@m", { scopes: "crm.clients.read.all" });
check(/Not allowed/.test(await fails(() => saveChain("MZ-1", []))), "needs edit listings");
await as("asha@m", ALL);
await saveChain("MZ-1", [{ broker_id: id.A, pct: 30 }, { broker_id: id.B, pct: 40 }]);

console.log("split");
const deal = await val("insert into public.crm_clients (name, status, closed_property_id, payment_status, assigned_to) values ('T','closed_by_us','BLR-HSR-00001','awaited','exec@m') returning id");
const split = (total, shares = null) => db.query("select public.crm_deal_split_save($1, $2, $3::jsonb)", [deal, total, shares && JSON.stringify(shares)]);
const shares = () => rows("select s.id, b.name, s.amount::float amount, s.paid_by, s.paid_at from public.crm_deal_shares s join public.crm_brokers b on b.id = s.broker_id where client_id = $1 order by position", [deal]);
const ours = async () => Number(await val("select brokerage_amount from public.crm_clients where id = $1", [deal]));
await as("exec@m", { staff: "" });
await split(40001);
let s = await shares();
check(s.map((x) => x.name + x.amount).join() === "A12000,B16000" && await ours() === 12001, "an executive closes with the flat's own chain, by its code; rupees add up", s);
check(/Not allowed/.test(await fails(() => db.query("select public.crm_deal_share_paid($1, true)", [s[0].id]))), "an executive can't mark a broker paid");
await as("asha@m", ALL);
await saveChain("MZ-1", [{ broker_id: id.C, pct: 50 }]);
check((await shares()).length === 2, "changing the flat leaves the closed deal");
await split(50000, [{ broker_id: id.A, pct: 20 }, { broker_id: id.B, pct: 40 }]);
s = await shares();
check(s.map((x) => x.amount).join() === "10000,20000" && await ours() === 20000, "edited at closing", s);
await db.query("select public.crm_deal_share_paid($1, true)", [s[0].id]);
s = await shares();
check(s[0].paid_by === "asha@m" && s[0].paid_at && !s[1].paid_at, "paid, by whom and when");
check(/A already marked paid/.test(await fails(() => split(60000, [{ broker_id: id.A, pct: 20 }]))), "a paid share can't change");
check(/A already marked paid/.test(await fails(() => split(50000, []))), "nor be removed");
await split(50000, [{ broker_id: id.A, pct: 20 }, { broker_id: id.C, pct: 30 }]);
s = await shares();
check(s[0].paid_at && s[0].paid_by === "asha@m" && s[1].name === "C" && await ours() === 25000, "the others can; paid stays paid", s);
await as("other@m", { ...ALL, city: "Pune" });
check(/Not allowed/.test(await fails(() => split(1, []))), "another city's staff can't");
await as("asha@m", { scopes: "crm.clients.write,crm.clients.read.assigned" });
check(/Not allowed/.test(await fails(() => split(1, []))), "nor staff whose client it isn't");

console.log("approved");
await db.query("update public.crm_clients set payment_status = 'approved' where id = $1", [deal]);
await as("asha@m", ALL);
check(/super admin/.test(await fails(() => split(50000, [{ broker_id: id.A, pct: 20 }]))), "approved: the team can't change the split");
check(/super admin/.test(await fails(() => db.query("update public.crm_clients set brokerage_amount = 1 where id = $1", [deal]))), "nor the amount directly");
await db.query("select public.crm_deal_share_paid($1, true)", [s[1].id]);
await db.query("select public.crm_deal_share_paid($1, false)", [s[1].id]);
check(!(await shares())[1].paid_at, "payouts still go through, and can be undone");
await as("boss@m");
await split(50000, [{ broker_id: id.A, pct: 20 }, { broker_id: id.C, pct: 20 }]);
check(await ours() === 30000, "the super admin can");
check(/changed after approval/.test(await val("select string_agg(body, '|') from public.crm_activities")), "and it is logged");
check(/already marked paid/.test(await fails(() => split(null, [{ broker_id: id.A, pct: 20 }]))), "clearing the total is refused while someone is paid");

console.log("access");
await db.query("delete from public.crm_brokers where id = $1", [id.A]);
check(await val("select count(*)::int from public.crm_brokers where id = $1", [id.A]) === 1, "a broker on a deal stays in the directory");
await db.query("delete from public.crm_brokers where id = $1", [id.D]);
check(await val("select count(*)::int from public.crm_brokers where id = $1", [id.D]) === 0, "an unused one goes");
await as("tenant@x", { staff: "" });
await db.exec("set role authenticated");
check(await val("select count(*)::int from public.inventory_brokers") === 0 && await val("select count(*)::int from public.crm_deal_shares") === 0, "a tenant reads nothing");
check(/permission denied/.test(await fails(() => db.query("delete from public.inventory_brokers"))), "nobody writes the tables directly");
await as("asha@m", ALL);
check(await val("select count(*)::int from public.crm_deal_shares") === 2, "staff read a deal's split");
await db.exec("reset role; set role anon");
check(/permission denied/.test(await fails(() => db.query("select * from public.inventory_brokers"))), "anon has no grant");
check(/permission denied/.test(await fails(() => db.query("select public.crm_flat_brokers_save('MZ-1','[]')"))), "nor the functions");
await db.exec("reset role");
await db.query("delete from public.crm_clients where id = $1", [deal]);
await db.query("delete from public.inventory where property_id = 'MZ-1'");
check(await val("select count(*)::int from public.crm_deal_shares") === 0, "deleting a client or a flat still works");
console.log(passed ? "\nALL PASSED" : "\nSOME FAILED");
process.exit(passed ? 0 : 1);
