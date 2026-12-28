-- ════════════════════════════════════════════════════════════════════════════
-- Number lock: nobody but the owner's two accounts gets a full phone number
-- from the database unless they are allowed that one number.
--
--   gateway   Everyone who can see other people's numbers (CRM staff, partners,
--             owners, society members, rent vendors) must reach the database
--             through moveazy.co.in/api/gate, which swaps every number in every
--             answer for a stand-in (598xxxx210, pn_private.aliases). pn_pre_request turns away their direct
--             calls (403 MZGATE): the app then retries through the gateway.
--   reveal    Tapping a stand-in asks pn_reveal for that one number. It answers only
--             when the person may have it (own client, a flat they handle, a
--             lead given to them, ...) and logs every ask.
--   claim     Staff take an unassigned lead (pn_claim); then it is theirs.
--   connect   Owners never get tenants' or visitors' numbers: pn_connect asks
--             the flat's handler (else the city's Inventory Head) to connect them.
--
-- Full numbers, untouched and unlogged: yatharth200018@gmail.com and
-- yatharthinstinct@gmail.com. Tenants and visitors are not gated: they can't
-- read anyone else's number anyway (row rules).
--
-- Idempotent. Run after crm_staff_watch.sql. Then, once:
--   alter role authenticator set pgrst.db_pre_request = 'public.pn_pre_request';
--   notify pgrst, 'reload config';
-- (kept outside the transaction below so a failure there can't undo the rest).
-- ════════════════════════════════════════════════════════════════════════════

begin;

/* ── Keys the gateway needs (only the service role reads them) ──────────────── */

create schema if not exists pn_private;
revoke all on schema pn_private from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then execute 'revoke all on schema pn_private from anon, authenticated'; end if;
end $$;

create table if not exists pn_private.keys (
  id         int primary key default 1 check (id = 1),
  gate       text not null,   -- header the gateway sends: proves a request came through it
  created_at timestamptz not null default now()
);
insert into pn_private.keys (gate)
select replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '')
on conflict (id) do nothing;
revoke all on pn_private.keys from public;

/**
 * Stand-ins. Every real number a gated person is sent becomes a stand-in that
 * starts with 5 (no Indian mobile does), keeps the first two and last three
 * digits (what 98•••••210 shows anyway) and four random ones: 598xxxx210. The
 * same number always gets the same stand-in. Only the gateway (service role)
 * reads this table.
 */
create table if not exists pn_private.aliases (
  real10     text primary key check (real10 ~ '^[6-9][0-9]{9}$'),
  alias10    text not null unique check (alias10 ~ '^5[0-9]{9}$'),
  created_at timestamptz not null default now()
);
revoke all on pn_private.aliases from public;

/** For the gateway, as the service role: { gate }. */
create or replace function public.pn_gateway_keys()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object('gate', k.gate) from pn_private.keys k where k.id = 1;
$$;

/** Stand-ins for some real numbers, made the first time: { real: alias }. Service role only. */
create or replace function public.pn_aliases_for(p_reals text[])
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  r     text;
  tries int;
  made  text;
begin
  foreach r in array coalesce(p_reals, '{}') loop
    continue when r !~ '^[6-9][0-9]{9}$' or exists (select 1 from pn_private.aliases a where a.real10 = r);
    tries := 0;
    loop
      tries := tries + 1;
      made := case when tries <= 40
                   then '5' || left(r, 2) || lpad((floor(random() * 10000))::int::text, 4, '0') || right(r, 3)
                   else '5' || lpad((floor(random() * 1000000000))::bigint::text, 9, '0') end;
      begin
        insert into pn_private.aliases (real10, alias10) values (r, made) on conflict (real10) do nothing;
        exit;
      exception when unique_violation then
        exit when tries > 80;
      end;
    end loop;
  end loop;
  return coalesce((select jsonb_object_agg(a.real10, a.alias10) from pn_private.aliases a where a.real10 = any (p_reals)), '{}'::jsonb);
end;
$$;

/** Real numbers behind some stand-ins: { alias: real } (unknown ones left out). Service role only. */
create or replace function public.pn_reals_for(p_aliases text[])
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_object_agg(a.alias10, a.real10), '{}'::jsonb) from pn_private.aliases a where a.alias10 = any (p_aliases);
$$;

/* ── Who ───────────────────────────────────────────────────────────────────── */

/** The last ten digits of a number as written: '+91 98801-44556' → '9880144556'. */
create or replace function public.pn10(p text)
returns text
language sql
immutable
parallel safe
as $$ select right(regexp_replace(coalesce(p, ''), '\D', '', 'g'), 10) $$;

create or replace function public.pn_me()
returns text
language sql
stable
as $$ select lower(coalesce(auth.jwt() ->> 'email', '')) $$;

/** The owner's own two accounts: every number, as it is. */
create or replace function public.pn_full_viewer()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select public.pn_me() in ('yatharth200018@gmail.com', 'yatharthinstinct@gmail.com') $$;

create or replace function public.pn_is_staff()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select exists (select 1 from public.admin_roles r where lower(r.email) = public.pn_me()) $$;

create or replace function public.pn_is_partner()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select auth.uid() is not null and exists (select 1 from public.broker_partners b where b.user_id = auth.uid()) $$;

create or replace function public.pn_is_owner()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select auth.uid() is not null and (
       exists (select 1 from public.owner_accounts o where o.user_id = auth.uid())
    or exists (select 1 from public.owner_buildings b where b.owner_id = auth.uid())
    or exists (select 1 from public.inventory i where i.poster_id = auth.uid())
    or exists (select 1 from public.inventory i where i.owner_id = auth.uid()));
$$;

/** Can this account see anybody else's number anywhere? Then it goes through the gateway. */
create or replace function public.pn_needs_gateway()
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me  text := public.pn_me();
  uid uuid := auth.uid();
  hit boolean := false;
begin
  if uid is null or public.pn_full_viewer() then return false; end if;
  if public.pn_is_staff() or public.pn_is_partner() or public.pn_is_owner() then return true; end if;
  if exists (select 1 from public.society_members s where s.user_id = uid and s.status = 'active') then return true; end if;
  if exists (select 1 from public.rent_vendors v where lower(v.email) = me) then return true; end if;
  if to_regclass('public.marketing_access') is not null then
    execute 'select exists (select 1 from public.marketing_access m where lower(m.email) = $1)' into hit using me;
    if hit then return true; end if;
  end if;
  if to_regclass('public.dashboard_access') is not null then
    execute 'select exists (select 1 from public.dashboard_access d where lower(d.email) = $1)' into hit using me;
    if hit then return true; end if;
  end if;
  if to_regclass('public.admin_allowlist') is not null then
    execute 'select exists (select 1 from public.admin_allowlist a where lower(a.email) = $1)' into hit using me;
    if hit then return true; end if;
  end if;
  return false;
end;
$$;

/** Did this request come through the gateway? */
create or replace function public.pn_gate_ok()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((nullif(current_setting('request.headers', true), '')::json ->> 'x-mz-gate')
                  = (select k.gate from pn_private.keys k where k.id = 1), false);
$$;

/**
 * Runs before every API request (PostgREST db-pre-request). Never breaks the
 * site: anything unexpected lets the request through; only a gated account
 * calling directly is turned away.
 */
create or replace function public.pn_pre_request()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  block boolean := false;
begin
  begin
    if coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role', '') = 'authenticated'
       and not public.pn_gate_ok() then
      block := public.pn_needs_gateway();
    end if;
  exception when others then
    block := false;
  end;
  if block then
    raise sqlstate 'PT403' using message = 'MZGATE', detail = 'Open MovEazy at moveazy.co.in to continue.';
  end if;
end;
$$;

/** 'full', 'gate' or 'direct': how the app should talk to the database for me. */
create or replace function public.pn_my_mode()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select case when public.pn_full_viewer() then 'full' when public.pn_needs_gateway() then 'gate' else 'direct' end;
$$;

/* ── Tables ────────────────────────────────────────────────────────────────── */

/** MovEazy's own numbers: never sealed. Only the super admin edits. */
create table if not exists public.pn_public_numbers (
  phone10 text primary key check (phone10 ~ '^[6-9][0-9]{9}$'),
  label   text not null default '',
  added_at timestamptz not null default now()
);

/** Every ask for a number, allowed or not. */
create table if not exists public.pn_reveal_log (
  id      bigserial primary key,
  at      timestamptz not null default now(),
  uid     uuid,
  email   text not null default '',
  phone10 text not null,
  kind    text not null default 'show',
  allowed boolean not null,
  rule    text not null default '',
  page    text not null default ''
);
create index if not exists pn_reveal_log_who_idx on public.pn_reveal_log (email, at desc);

/** An owner asking MovEazy to connect them with a tenant or visitor. */
create table if not exists public.pn_connect_requests (
  id           uuid primary key default gen_random_uuid(),
  owner_uid    uuid not null,
  owner_name   text not null default '',
  owner_phone  text not null default '',
  phone10      text not null,
  person_name  text not null default '',
  property_id  text not null default '',
  building_id  uuid,
  city         text not null default '',
  handler      text not null default '',
  status       text not null default 'open' check (status in ('open', 'done')),
  page         text not null default '',
  created_at   timestamptz not null default now(),
  done_at      timestamptz,
  done_by      text not null default ''
);
create unique index if not exists pn_connect_one_open on public.pn_connect_requests (owner_uid, phone10) where status = 'open';
create index if not exists pn_connect_handler_idx on public.pn_connect_requests (handler, status);

do $$
declare
  t text;
begin
  foreach t in array array['pn_public_numbers', 'pn_reveal_log', 'pn_connect_requests'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public', t);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on public.%I from anon, authenticated', t);
      execute format('grant select on public.%I to authenticated', t);
    end if;
    execute format('drop policy if exists "pn super admin reads" on public.%I', t);
    execute format('create policy "pn super admin reads" on public.%I for select to authenticated using (public.is_super_admin())', t);
  end loop;
end $$;
drop policy if exists "pn handler reads" on public.pn_connect_requests;
create policy "pn handler reads" on public.pn_connect_requests for select to authenticated
  using (lower(handler) = public.pn_me() or owner_uid = auth.uid());
grant insert, delete on public.pn_public_numbers to authenticated;
drop policy if exists "pn super admin writes" on public.pn_public_numbers;
create policy "pn super admin writes" on public.pn_public_numbers for all to authenticated
  using (public.is_super_admin()) with check (public.is_super_admin());

-- Lookups by number.
create index if not exists crm_clients_pn10_idx on public.crm_clients (public.pn10(phone));
create index if not exists broker_partners_pn10_idx on public.broker_partners (public.pn10(phone));

/* ── My own numbers, and MovEazy's: never sealed for me ───────────────────── */

create or replace function public.pn_visible_numbers()
returns text[]
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(array_agg(distinct n) filter (where n ~ '^[6-9][0-9]{9}$'), '{}') from (
    select public.pn10(phone) n from public.user_profiles where id = auth.uid()
    union all select public.pn10(phone) from public.profiles where id = auth.uid()
    union all select public.pn10(phone) from public.broker_partners where user_id = auth.uid()
    union all select public.pn10(alt_phone) from public.broker_partners where user_id = auth.uid()
    union all select public.pn10(phone) from public.owner_accounts where user_id = auth.uid()
    union all select public.pn10(phone) from public.society_members where user_id = auth.uid()
    union all select public.pn10(phone) from public.rent_vendors where lower(email) = public.pn_me() and public.pn_me() <> ''
    union all select public.pn10(phone) from auth.users where id = auth.uid()
    union all select phone10 from public.pn_public_numbers
  ) x;
$$;

/* ── The rules: may I have this number? ───────────────────────────────────── */

/** Flats a staff member handles: uploaded, edited, or tied to their own clients. Heads: their cities. */
create or replace function public.pn_staff_flats(p_me text)
returns setof text
language sql
stable
security definer
set search_path = public
as $$
  select property_id from public.inventory_private where lower(coalesce(created_by, '')) = p_me
  union select a.entity_id from public.crm_staff_activity a
         where lower(a.actor) = p_me and a.entity = 'flat' and a.kind in ('record_added', 'record_changed', 'flat_added', 'flat_edited')
  union select s.property_id from public.crm_shortlists s join public.crm_clients c on c.id = s.client_id where lower(c.assigned_to) = p_me
  union select unnest(cs.property_ids) from public.crm_curated_shares cs join public.crm_clients c on c.id = cs.client_id where lower(c.assigned_to) = p_me
  union select i.property_id from public.inventory i
         join public.admin_roles r on lower(r.email) = p_me and r.role = 'city_inventory_head'
        where i.city = any (r.cities);
$$;

/** Partners and brokers a staff member works with. */
create or replace function public.pn_staff_partners(p_me text)
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select a.broker_id from public.partner_lead_assignments a join public.crm_clients c on c.id = a.client_id where lower(c.assigned_to) = p_me
  union select b.broker_id from public.inventory_brokers b where b.property_id in (select public.pn_staff_flats(p_me))
  union select i.broker_id from public.inventory i where i.broker_id is not null and i.property_id in (select public.pn_staff_flats(p_me))
  union select l.broker_id from public.partner_listings l where l.property_id in (select public.pn_staff_flats(p_me));
$$;

/** Contact numbers of some flats (owner, poster, point of contact, building). */
create or replace function public.pn_flat_has_number(p_flats text[], p_ten text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.inventory i where i.property_id = any (p_flats)
                   and p_ten in (public.pn10(i.phone), public.pn10(i.poster_phone), public.pn10(i.poster_phone2)))
      or exists (select 1 from public.inventory_private p where p.property_id = any (p_flats)
                   and p_ten in (public.pn10(p.owner_phone), public.pn10(p.poc_phone)))
      or exists (select 1 from public.partner_property_contacts c where c.property_id = any (p_flats) and public.pn10(c.phone) = p_ten)
      or exists (select 1 from public.society_flats s where s.property_id = any (p_flats) and public.pn10(s.owner_phone) = p_ten)
      or exists (select 1 from public.owner_buildings b join public.inventory i on i.building_id = b.id
                  where i.property_id = any (p_flats)
                    and p_ten in (public.pn10(b.owner_phone), public.pn10(b.poster_phone), public.pn10(b.poster_phone2),
                                  public.pn10(b.caretaker_phone), public.pn10(b.manager_phone), public.pn10(b.instant_poc_phone)));
$$;

/** Why I may have this number ('own client', ...), or null. */
create or replace function public.pn_rule(p_ten text)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me    text := public.pn_me();
  uid   uuid := auth.uid();
  flats text[];
  ids   uuid[];
begin
  if length(coalesce(p_ten, '')) <> 10 then return null; end if;
  if public.pn_full_viewer() then return 'full'; end if;
  if p_ten = any (public.pn_visible_numbers()) then return 'own number'; end if;

  -- CRM staff.
  if public.pn_is_staff() then
    if exists (select 1 from public.crm_clients c where public.pn10(c.phone) = p_ten and lower(coalesce(c.assigned_to, '')) = me) then
      return 'own client';
    end if;
    if exists (select 1 from public.pn_connect_requests r where r.status = 'open' and lower(r.handler) = me
                 and p_ten in (r.phone10, public.pn10(r.owner_phone))) then
      return 'connect request';
    end if;
    if exists (select 1 from public.building_tenant_tracks t where public.pn10(t.phone) = p_ten
                 and (lower(coalesce(t.created_by, '')) = me
                      or t.client_id in (select id from public.crm_clients where lower(coalesce(assigned_to, '')) = me))) then
      return 'own tenant track';
    end if;
    if exists (select 1 from public.ad_visit_bookings v where public.pn10(v.phone) = p_ten
                 and v.client_id in (select id from public.crm_clients where lower(coalesce(assigned_to, '')) = me)) then
      return 'own client';
    end if;
    select array_agg(f) into flats from public.pn_staff_flats(me) f;
    if flats is not null and public.pn_flat_has_number(flats, p_ten) then return 'flat they handle'; end if;
    select array_agg(p) into ids from public.pn_staff_partners(me) p;
    if ids is not null and exists (select 1 from public.broker_partners b where b.user_id = any (ids)
                                     and p_ten in (public.pn10(b.phone), public.pn10(b.alt_phone))) then
      return 'partner they work with';
    end if;
    if exists (select 1 from public.crm_brokers b where public.pn10(b.phone) = p_ten and lower(coalesce(b.created_by, '')) = me) then
      return 'broker they added';
    end if;
    if exists (select 1 from public.crm_broker_marks m where public.pn10(m.phone) = p_ten and lower(coalesce(m.marked_by, '')) = me) then
      return 'broker they marked';
    end if;
  end if;

  -- Partners.
  if uid is not null and public.pn_is_partner() then
    if exists (select 1 from public.partner_leads l where l.broker_id = uid and public.pn10(l.phone) = p_ten)
       or exists (select 1 from public.partner_tenants t where t.broker_id = uid and public.pn10(t.phone) = p_ten)
       or exists (select 1 from public.hunters h where h.broker_id = uid and public.pn10(h.phone) = p_ten)
       or exists (select 1 from public.partner_lead_assignments a join public.crm_clients c on c.id = a.client_id
                   where a.broker_id = uid and public.pn10(c.phone) = p_ten)
       or exists (select 1 from public.owner_building_leads o where o.broker_id = uid and public.pn10(o.phone) = p_ten)
       or exists (select 1 from public.broker_whatsapp_contacts w where w.broker_id = uid and public.pn10(w.customer_phone) = p_ten)
       or exists (select 1 from public.society_leads s where s.partner_id = uid and public.pn10(s.phone) = p_ten) then
      return 'lead given to them';
    end if;
    select array_agg(distinct f) into flats from (
      select property_id f from public.inventory where poster_id = uid or broker_id = uid
      union select property_id from public.partner_listings where broker_id = uid
      union select property_id from public.inventory_brokers where broker_id = uid) x;
    if flats is not null and public.pn_flat_has_number(flats, p_ten) then return 'their own flat'; end if;
    if exists (select 1 from public.society_prospect_contacts c where c.partner_id = uid and public.pn10(c.phone) = p_ten)
       or exists (select 1 from public.society_flats s where s.created_by = uid and public.pn10(s.owner_phone) = p_ten) then
      return 'society they added';
    end if;
    if exists (select 1 from public.partner_group_pending g where g.added_by = uid and public.pn10(g.phone) = p_ten) then
      return 'partner they invited';
    end if;
    if exists (select 1 from public.broker_partners b
                where p_ten in (public.pn10(b.phone), public.pn10(b.alt_phone))
                  and (b.user_id in (select m2.user_id from public.partner_group_members m1
                                       join public.partner_group_members m2 on m2.group_id = m1.group_id
                                      where m1.user_id = uid)
                       or b.user_id in (select b2.broker_id from public.inventory_brokers b1
                                          join public.inventory_brokers b2 on b2.property_id = b1.property_id
                                         where b1.broker_id = uid))) then
      return 'partner in their group or deal';
    end if;
  end if;

  -- Owners: their own building's staff, and the partner on their flats. Never tenants or visitors.
  if uid is not null and public.pn_is_owner() then
    if exists (select 1 from public.owner_buildings b where b.owner_id = uid
                 and p_ten in (public.pn10(b.caretaker_phone), public.pn10(b.manager_phone), public.pn10(b.instant_poc_phone),
                               public.pn10(b.owner_phone), public.pn10(b.poster_phone), public.pn10(b.poster_phone2))) then
      return 'their building';
    end if;
    if exists (select 1 from public.broker_partners p
                where p_ten in (public.pn10(p.phone), public.pn10(p.alt_phone))
                  and (p.user_id in (select broker_id from public.inventory where (poster_id = uid or owner_id = uid) and broker_id is not null)
                       or p.user_id in (select broker_id from public.owner_buildings where owner_id = uid and broker_id is not null))) then
      return 'partner on their flat';
    end if;
  end if;

  -- Society members: the flat owners of their own building.
  if uid is not null and exists (select 1 from public.society_flats f join public.society_members m on m.building_id = f.building_id
                                   where m.user_id = uid and m.status = 'active' and public.pn10(f.owner_phone) = p_ten) then
    return 'their society';
  end if;

  -- Rent vendors: owner and tenant of their own open agreements.
  if exists (select 1 from public.rent_agreement_parties p
               join public.rent_agreements a on a.id = p.agreement_id
               join public.rent_vendors v on v.id = a.vendor_id
              where lower(v.email) = me and me <> ''
                and (a.status in ('with_vendor', 'ready_to_sign', 'partially_signed') or (a.source = 'shop' and a.status <> 'cancelled'))
                and public.pn10(p.mobile) = p_ten) then
    return 'their agreement';
  end if;

  return null;
end;
$$;

/** An unassigned client with this number that staff may take (in their cities). */
create or replace function public.pn_claimable(p_ten text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select c.id from public.crm_clients c
   where public.pn_is_staff() and public.pn10(c.phone) = p_ten and coalesce(c.assigned_to, '') = ''
     and public.crm_city_ok(c.city)
   order by c.created_at desc limit 1;
$$;

/** Does this number belong to someone tied to one of my flats or buildings (so I may ask to connect)? */
create or replace function public.pn_owner_tied(p_ten text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with mine as (
    select property_id, building_id, city from public.inventory where poster_id = auth.uid() or owner_id = auth.uid()
  ), my_b as (
    select id, city_of from (select b.id, coalesce((select i.city from public.inventory i where i.building_id = b.id limit 1), '') city_of
                               from public.owner_buildings b where b.owner_id = auth.uid()) q
    union select building_id, city from mine where building_id is not null
  )
  select to_jsonb(x) from (
    select coalesce(nullif(l.name, ''), '') person, '' property_id, l.building_id, (select city_of from my_b where id = l.building_id limit 1) city
      from public.owner_building_leads l where l.building_id in (select id from my_b) and public.pn10(l.phone) = p_ten
    union all
    select coalesce(t.name, ''), '', t.building_id, (select city_of from my_b where id = t.building_id limit 1)
      from public.building_tenant_tracks t where t.building_id in (select id from my_b) and public.pn10(t.phone) = p_ten
    union all
    select coalesce(e.name, ''), '', e.building_id, (select city_of from my_b where id = e.building_id limit 1)
      from public.building_call_events e where e.building_id in (select id from my_b) and public.pn10(e.phone) = p_ten
    union all
    select coalesce(v.name, ''), coalesce(v.property_id, ''), v.building_id, coalesce((select city from mine where property_id = v.property_id limit 1), '')
      from public.ad_visit_bookings v
     where (v.property_id in (select property_id from mine) or v.building_id in (select id from my_b)) and public.pn10(v.phone) = p_ten
    union all
    select coalesce(t.name, ''), coalesce(t.property_id, ''), null::uuid, coalesce((select city from mine where property_id = t.property_id limit 1), '')
      from public.tenants t where (t.poster_id = auth.uid() or t.property_id in (select property_id from mine)) and public.pn10(t.phone) = p_ten
  ) x limit 1;
$$;

/**
 * Ask for one number: { ok, phone } or { ok: false, reason } where reason is
 * 'claim' (staff: an unassigned lead — take it first), 'owner' (ask MovEazy to
 * connect) or 'not_yours'. Every ask is logged; staff asks also show in Staff
 * activity, with its warnings.
 */
create or replace function public.pn_reveal(p_phone text, p_kind text default 'show', p_page text default '')
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  ten  text := public.pn10(p_phone);
  kind text := case when p_kind in ('show', 'call', 'whatsapp') then p_kind else 'show' end;
  rule text;
  why  text;
begin
  if ten !~ '^[6-9][0-9]{9}$' then return jsonb_build_object('ok', false, 'reason', 'bad'); end if;
  if auth.uid() is null then return jsonb_build_object('ok', false, 'reason', 'not_yours'); end if;
  rule := public.pn_rule(ten);
  if rule = 'full' then return jsonb_build_object('ok', true, 'phone', ten); end if;
  insert into public.pn_reveal_log (uid, email, phone10, kind, allowed, rule, page)
  values (auth.uid(), public.pn_me(), ten, kind, rule is not null, coalesce(rule, ''), left(coalesce(p_page, ''), 200));
  if rule is not null then
    if rule <> 'own number' and public.crm_is_watched_staff() then
      perform public.crm_log_number(case kind when 'call' then 'call_number' when 'whatsapp' then 'whatsapp_number' else 'show_number' end,
                                    ten, coalesce(p_page, ''));
    end if;
    return jsonb_build_object('ok', true, 'phone', ten, 'rule', rule);
  end if;
  why := case
    when public.pn_claimable(ten) is not null then 'claim'
    when public.pn_is_owner() and public.pn_owner_tied(ten) is not null then 'owner'
    else 'not_yours' end;
  return jsonb_build_object('ok', false, 'reason', why);
end;
$$;

/** Staff take an unassigned lead with this number; then it is theirs and the number shows. */
create or replace function public.pn_claim(p_phone text, p_page text default '')
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  ten text := public.pn10(p_phone);
  cid uuid;
  me  text := public.pn_me();
begin
  if not public.pn_is_staff() then raise exception 'Only the CRM team can take leads.' using errcode = '42501'; end if;
  cid := public.pn_claimable(ten);
  if cid is null then return jsonb_build_object('ok', false, 'reason', 'taken'); end if;
  update public.crm_clients set assigned_to = me where id = cid and coalesce(assigned_to, '') = '';
  if not found then return jsonb_build_object('ok', false, 'reason', 'taken'); end if;
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (cid, me, 'system', 'Took this lead', jsonb_build_object('source', 'number_lock'));
  return public.pn_reveal(ten, 'show', p_page) || jsonb_build_object('client_id', cid);
end;
$$;

/** The staff member who handles a flat or building, else that city's Inventory Head, else the super admin. */
create or replace function public.pn_flat_handler(p_flat text, p_building uuid, p_city text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select lower(p.created_by) from public.inventory_private p
      where (p.property_id = p_flat or p.property_id in (select i.property_id from public.inventory i where i.building_id = p_building))
        and coalesce(p.created_by, '') <> ''
        and exists (select 1 from public.admin_roles r where lower(r.email) = lower(p.created_by))
      order by (p.property_id = p_flat) desc limit 1),
    (select lower(a.actor) from public.crm_staff_activity a
      where a.entity = 'flat' and a.kind in ('record_added', 'flat_added')
        and (a.entity_id = p_flat or a.entity_id in (select i.property_id from public.inventory i where i.building_id = p_building))
        and exists (select 1 from public.admin_roles r where lower(r.email) = lower(a.actor))
      order by a.at desc limit 1),
    (select lower(r.email) from public.admin_roles r
      where r.role = 'city_inventory_head' and coalesce(p_city, '') <> '' and p_city = any (r.cities)
      order by r.created_at limit 1),
    'yatharth200018@gmail.com');
$$;

/** An owner asks MovEazy to connect them with a tenant or visitor. */
create or replace function public.pn_connect(p_phone text, p_page text default '')
returns jsonb
language plpgsql
volatile
security definer
set search_path = public
as $$
declare
  ten   text := public.pn10(p_phone);
  tie   jsonb;
  flat  text;
  bld   uuid;
  city  text;
  who   text;
  oname text;
  ophone text;
  rid   uuid;
  page_flat text := substring(coalesce(p_page, '') from '([A-Z]{2,4}-[A-Z0-9]{2,6}-[0-9]{3,6}|MZ-[A-Z0-9]{6})');
begin
  if auth.uid() is null or not public.pn_is_owner() then raise exception 'Only owners can ask this.' using errcode = '42501'; end if;
  tie := public.pn_owner_tied(ten);
  if tie is null then return jsonb_build_object('ok', false, 'reason', 'not_yours'); end if;
  flat := coalesce(nullif(tie ->> 'property_id', ''),
                   (select i.property_id from public.inventory i
                     where (i.property_id = page_flat or i.code = page_flat) and (i.poster_id = auth.uid() or i.owner_id = auth.uid()) limit 1), '');
  bld  := nullif(tie ->> 'building_id', '')::uuid;
  city := coalesce(nullif(tie ->> 'city', ''), (select i.city from public.inventory i where i.property_id = flat), '');
  who  := public.pn_flat_handler(flat, bld, city);
  select coalesce(nullif(o.name, ''), nullif(u.name, ''), 'An owner'), coalesce(nullif(o.phone, ''), u.phone, '')
    into oname, ophone
    from (select auth.uid() id) me
    left join public.owner_accounts o on o.user_id = me.id
    left join public.user_profiles u on u.id = me.id;

  select id into rid from public.pn_connect_requests where owner_uid = auth.uid() and phone10 = ten and status = 'open';
  if rid is not null then return jsonb_build_object('ok', true, 'already', true); end if;

  insert into public.pn_connect_requests (owner_uid, owner_name, owner_phone, phone10, person_name, property_id, building_id, city, handler, page)
  values (auth.uid(), oname, coalesce(ophone, ''), ten, coalesce(tie ->> 'person', ''), coalesce(flat, ''), bld, city, who, left(coalesce(p_page, ''), 200))
  returning id into rid;

  insert into public.crm_notifications (for_email, type, title, body, actor_email)
  select e, 'owner_connect', 'Owner asks to be connected',
         oname || ' wants to talk to ' || coalesce(nullif(tie ->> 'person', ''), 'a person who contacted their flat')
         || coalesce(' about ' || nullif(public.crm_head_flat_label(flat), ''), '') || '. Call both and connect them.',
         public.pn_me()
    from (select who e union select 'yatharth200018@gmail.com') x;
  return jsonb_build_object('ok', true, 'id', rid);
end;
$$;

/** The handler (or the super admin) marks a connect request done. */
create or replace function public.pn_connect_done(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.pn_connect_requests
     set status = 'done', done_at = now(), done_by = public.pn_me()
   where id = p_id and status = 'open' and (lower(handler) = public.pn_me() or public.is_super_admin());
  if not found then raise exception 'That request is not yours or already done.' using errcode = '42501'; end if;
end;
$$;

/** Open connect requests for me (handler), or everyone's for the super admin. */
create or replace function public.pn_connect_list()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', r.id, 'owner_name', r.owner_name, 'owner_phone', r.owner_phone, 'phone', r.phone10,
           'person_name', r.person_name, 'property_id', r.property_id, 'city', r.city, 'handler', r.handler,
           'created_at', r.created_at, 'flat', public.crm_head_flat_label(r.property_id))
           order by r.created_at desc), '[]'::jsonb)
    from public.pn_connect_requests r
   where r.status = 'open' and (lower(r.handler) = public.pn_me() or public.is_super_admin());
$$;

/* ── Access ────────────────────────────────────────────────────────────────── */

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.pn_gateway_keys()', 'public.pn_aliases_for(text[])', 'public.pn_reals_for(text[])', 'public.pn_gate_ok()', 'public.pn_staff_flats(text)', 'public.pn_staff_partners(text)',
    'public.pn_flat_has_number(text[], text)', 'public.pn_rule(text)', 'public.pn_claimable(text)', 'public.pn_owner_tied(text)',
    'public.pn_flat_handler(text, uuid, text)', 'public.pn_needs_gateway()', 'public.pn_is_staff()', 'public.pn_is_partner()',
    'public.pn_is_owner()', 'public.pn_full_viewer()'] loop
    execute format('revoke all on function %s from public', f);
    if exists (select 1 from pg_roles where rolname = 'anon') then execute format('revoke all on function %s from anon, authenticated', f); end if;
  end loop;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.pn_gateway_keys() to service_role';
    execute 'grant execute on function public.pn_aliases_for(text[]) to service_role';
    execute 'grant execute on function public.pn_reals_for(text[]) to service_role';
  end if;
  foreach f in array array[
    'public.pn_reveal(text, text, text)', 'public.pn_claim(text, text)', 'public.pn_connect(text, text)',
    'public.pn_connect_done(uuid)', 'public.pn_connect_list()', 'public.pn_visible_numbers()', 'public.pn_my_mode()'] loop
    execute format('revoke all on function %s from public', f);
    if exists (select 1 from pg_roles where rolname = 'anon') then
      execute format('revoke all on function %s from anon', f);
      execute format('grant execute on function %s to authenticated', f);
    end if;
  end loop;
  -- Runs for every request, as whoever is calling.
  execute 'grant execute on function public.pn_pre_request() to public';
end $$;

commit;
