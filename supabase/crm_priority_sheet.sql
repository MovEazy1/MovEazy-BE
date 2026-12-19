-- ─────────────────────────────────────────────────────────────────────────────
-- Priority closures as a sheet, and the Calling executive role
-- (MovEazy-FE pages/crm/CrmPriorityPage.jsx, lib/prioritySheet.js).
--
-- Decided 2026-12-19:
--   * Every new client with a mobile number joins Priority closures by itself
--     (crm_priority_clients); numbers known to be brokers stay out. At launch
--     everyone still looking (not closed, not Ice, not Dormant) joins too.
--   * Calling executive (admin_roles.role = 'calling_executive', cities picked
--     on the Team page) sees ONLY the clients assigned to them. They are not
--     "CRM staff" to the database: is_crm_staff() is false for them, so every
--     staff-wide read and function is closed unless this file opens it. Their
--     two scopes are crm.clients.read.assigned and crm.sheet.work.
--   * A new client with nobody on it goes to the executive of that city with
--     the fewest open clients. The super admin, CRM managers and City Inventory
--     Heads reassign, one or many at once.
--   * Hot picks (crm_hot_picks): the flats the sheet's Properties dropdown
--     offers. Anyone on the sheet marks them; a flat stays one until it is
--     unmarked or no longer live.
--   * Extra columns (crm_sheet_columns): added, renamed and removed by the same
--     three roles; filled in by everyone (crm_sheet_cells).
--   * The sheet's status (crm_clients.sheet_status) has finer steps than the
--     CRM's own. Choosing one moves the CRM's status with it; a change made
--     anywhere else in the CRM clears it, and the sheet reads the CRM's again.
--   * Sending flats: one list link, the next follow-up becomes tomorrow 10 am,
--     and the status moves to Flats shared unless they are already past it.
--
-- Run AFTER crm_schema.sql, crm_payments.sql, crm_curated_shares.sql,
-- crm_curation.sql, crm_priority.sql, crm_follow_ups.sql, lead_types.sql,
-- multi_city.sql, visit_ad_pages.sql, moved_in.sql, crm_mark_broker.sql and
-- city_inventory_head.sql. Re-run it after re-running any of those: it patches
-- the guard of crm_follow_up_save, crm_client_property_interest, crm_ad_visits,
-- crm_ad_visit_stamp and crm_feedback_link. Safe to re-run.
-- ─────────────────────────────────────────────────────────────────────────────

begin;

/* ── Who is an executive ───────────────────────────────────────────────────── */

create or replace function public.crm_is_calling_exec()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.admin_roles r
                  where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
                    and r.role = 'calling_executive' and cardinality(r.scopes) > 0);
$$;

-- (crm_schema.sql carries the same definition.)
create or replace function public.is_crm_staff()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    public.is_super_admin()
    or exists (
      select 1
      from public.admin_roles r
      where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
        and cardinality(r.scopes) > 0
        and r.role <> 'calling_executive'
    );
$$;

/** The team that takes round-robin leads and summaries: not heads, not executives. */
create or replace function public.crm_team_emails()
returns setof text
language sql
stable
security definer
set search_path = public
as $$
  select distinct lower(e) from (
    select email as e from public.admin_roles where coalesce(role, '') not in ('city_inventory_head', 'calling_executive')
    union all select 'yatharth200018@gmail.com'
  ) x where coalesce(e, '') <> '';
$$;

/** The cities the signed-in team member works, in the usual order. */
create or replace function public.crm_my_cities()
returns text[]
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(array_agg(c.name order by c.sort), '{}') from public.cities c
   where c.active and (public.is_crm_staff() or public.crm_is_calling_exec()) and public.crm_city_ok(c.name);
$$;

/** The signed-in executive's clients; nothing for anyone else. */
create or replace function public.crm_exec_client_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select c.id from public.crm_clients c
   where public.crm_is_calling_exec()
     and lower(c.assigned_to) = lower(coalesce(auth.jwt() ->> 'email', ''))
     and (coalesce(c.attributed_to, 'moveazy') = 'moveazy' or c.via = 'qr');
$$;

create or replace function public.crm_exec_user_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select c.user_id from public.crm_clients c
   where c.user_id is not null and c.id in (select public.crm_exec_client_ids());
$$;

create or replace function public.crm_exec_mine(p_client uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.crm_exec_client_ids() x(id) where x.id = p_client);
$$;

/** May the signed-in person hand out clients and change the sheet's columns? */
create or replace function public.crm_sheet_lead()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.is_crm_staff() and public.has_admin_scope('crm.clients.write')
     and (public.has_admin_scope('crm.clients.read.all') or public.has_admin_scope('crm.clients.read.priority'));
$$;

/** May they work this client? Executives: their own. Heads: on the sheet, in their cities. Managers: their cities. */
create or replace function public.crm_sheet_can(p_client uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.crm_exec_mine(p_client)
      or (public.crm_sheet_lead()
          and exists (select 1 from public.crm_clients c where c.id = p_client and public.crm_city_ok(c.city))
          and (public.has_admin_scope('crm.clients.read.all') or public.crm_client_is_priority(p_client)));
$$;

/* ── What an executive reads and writes directly ───────────────────────────── */
-- (Their own clients they already read: "crm read clients", by assigned_to.)

drop policy if exists "crm exec update own clients" on public.crm_clients;
create policy "crm exec update own clients" on public.crm_clients for update to authenticated
  using (id in (select public.crm_exec_client_ids()))
  with check (public.crm_is_calling_exec() and lower(assigned_to) = lower(coalesce(auth.jwt() ->> 'email', '')));

drop policy if exists "crm exec read activities" on public.crm_activities;
create policy "crm exec read activities" on public.crm_activities for select to authenticated
  using (client_id in (select public.crm_exec_client_ids()));
drop policy if exists "crm exec append activities" on public.crm_activities;
create policy "crm exec append activities" on public.crm_activities for insert to authenticated
  with check (lower(actor_email) = lower(coalesce(auth.jwt() ->> 'email', '')) and client_id in (select public.crm_exec_client_ids()));

drop policy if exists "crm exec read shortlists" on public.crm_shortlists;
create policy "crm exec read shortlists" on public.crm_shortlists for select to authenticated
  using (client_id in (select public.crm_exec_client_ids()));
drop policy if exists "crm exec read requirements" on public.crm_client_requirements;
create policy "crm exec read requirements" on public.crm_client_requirements for select to authenticated
  using (client_id in (select public.crm_exec_client_ids()));
drop policy if exists "crm exec read priority" on public.crm_priority_clients;
create policy "crm exec read priority" on public.crm_priority_clients for select to authenticated
  using (client_id in (select public.crm_exec_client_ids()));
drop policy if exists "crm exec read settings" on public.crm_settings;
create policy "crm exec read settings" on public.crm_settings for select to authenticated
  using (public.crm_is_calling_exec());
drop policy if exists "crm exec read own clients answers" on public.user_requirements;
create policy "crm exec read own clients answers" on public.user_requirements for select to authenticated
  using (user_id in (select public.crm_exec_user_ids()));
drop policy if exists "crm exec read visit bookings" on public.visit_bookings;
create policy "crm exec read visit bookings" on public.visit_bookings for select to authenticated
  using (user_id in (select public.crm_exec_user_ids()));
drop policy if exists "crm exec stamp visit bookings" on public.visit_bookings;
create policy "crm exec stamp visit bookings" on public.visit_bookings for update to authenticated
  using (user_id in (select public.crm_exec_user_ids()))
  with check (user_id in (select public.crm_exec_user_ids()));

/** The live flats, for an executive: never the owner's or poster's name or number. */
create or replace function public.crm_exec_flats()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.crm_is_calling_exec() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'property_id', i.property_id, 'city', i.city, 'area', i.area, 'nearby_areas', i.nearby_areas, 'rent', i.rent,
             'deposit', i.deposit, 'flat_type', i.flat_type, 'bedrooms', i.bedrooms, 'furnishing', i.furnishing, 'title', i.title,
             'amenities', i.amenities, 'house_rules', i.house_rules, 'occupants_allowed', i.occupants_allowed, 'gender_pref', i.gender_pref,
             'cover_image_url', i.cover_image_url, 'status', i.status, 'created_at', i.created_at)
           order by i.created_at desc)
      from public.inventory i where i.status = 'published' and public.crm_city_ok(i.city)), '[]'::jsonb);
end;
$$;

-- The functions the Follow-ups and Visits screens call: open them to an
-- executive for their own clients. The live text is patched rather than copied,
-- so whatever else those functions do stays as it is.
do $do$
declare
  x     record;
  def   text;
  f_oid oid;
begin
  for x in select * from (values
    ('crm_follow_up_save',
     $a$if not public.is_crm_staff() or not public.has_admin_scope('crm.clients.write') then$a$,
     $b$if p ? 'owner' and public.crm_is_calling_exec() then raise exception 'Only a head can change who has this client.' using errcode = '42501'; end if;
  if not public.crm_exec_mine(p_client) and (not public.is_crm_staff() or not public.has_admin_scope('crm.clients.write')) then$b$),
    ('crm_client_property_interest',
     $a$and public.is_crm_staff()$a$,
     $b$and (public.is_crm_staff() or client_id in (select public.crm_exec_client_ids()))$b$),
    ('crm_ad_visits',
     $a$if not public.is_crm_staff() then$a$,
     $b$if not public.is_crm_staff() and not public.crm_is_calling_exec() then$b$),
    ('crm_ad_visits',
     $a$where a.slot_at >= now()$a$,
     $b$where (public.is_crm_staff() or a.client_id in (select public.crm_exec_client_ids())) and a.slot_at >= now()$b$),
    ('crm_ad_visit_stamp',
     $a$if not public.has_admin_scope('crm.clients.write') then$a$,
     $b$if not public.has_admin_scope('crm.clients.write')
     and not exists (select 1 from public.ad_visit_bookings v where v.id = p_id and public.crm_exec_mine(v.client_id)) then$b$),
    ('crm_feedback_link',
     $a$if not public.has_admin_scope('crm.clients.write') then$a$,
     $b$if not public.has_admin_scope('crm.clients.write') and not public.crm_exec_mine(p_client) then$b$)
  ) v(fn, was, now_is) loop
    select f.oid into f_oid from pg_proc f where f.pronamespace = 'public'::regnamespace and f.proname = x.fn;
    if f_oid is null then raise exception 'crm_priority_sheet: % is missing', x.fn; end if;
    def := pg_get_functiondef(f_oid);
    continue when position(x.now_is in def) > 0;
    if position(x.was in def) = 0 then raise exception 'crm_priority_sheet: the guard of % is not what this file expects', x.fn; end if;
    execute replace(def, x.was, x.now_is);
  end loop;
end $do$;

/* ── The sheet's own fields on a client ────────────────────────────────────── */

alter table public.crm_clients add column if not exists sheet_status text;
alter table public.crm_clients drop constraint if exists crm_clients_sheet_status_check;
alter table public.crm_clients add constraint crm_clients_sheet_status_check check (sheet_status is null or sheet_status in
  ('new', 'not_picked', 'talked', 'flats_shared', 'visit_booked', 'visit_done', 'negotiating', 'token_paid'));
alter table public.crm_clients add column if not exists sheet_office text not null default '';
-- A visit agreed on the phone. One the client booked on the site is in visit_bookings.
alter table public.crm_clients add column if not exists sheet_visit_at timestamptz;
alter table public.crm_clients add column if not exists sheet_visit_meta jsonb not null default '{}'::jsonb;

/** The CRM's status, an outcome or Ice changed somewhere else: the sheet follows it. */
create or replace function public.crm_clients_sheet_follow()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.sheet_status is not null and new.sheet_status is not distinct from old.sheet_status
     and (new.status is distinct from old.status
          or new.last_outcome_at is distinct from old.last_outcome_at
          or (coalesce(new.temperature, '') = 'ice') <> (coalesce(old.temperature, '') = 'ice')) then
    new.sheet_status := null;
  end if;
  if new.sheet_visit_at is distinct from old.sheet_visit_at then new.sheet_visit_meta := '{}'::jsonb; end if;
  -- Money is confirmed by the team, never by an executive.
  if new.payment_status is distinct from old.payment_status and coalesce(new.payment_status, '') in ('received', 'approved')
     and public.crm_is_calling_exec() then
    raise exception 'Only the team can confirm a payment.' using errcode = '42501';
  end if;
  return new;
end;
$$;
drop trigger if exists crm_clients_sheet_follow on public.crm_clients;
create trigger crm_clients_sheet_follow before update on public.crm_clients
  for each row execute function public.crm_clients_sheet_follow();

/* ── Joining the sheet, and whose it is ────────────────────────────────────── */

/** A broker's number: a MovEazy partner, in the Brokers directory, or marked by the team. */
create or replace function public.crm_is_broker_number(p_phone text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(p_phone, '') <> '' and (
    public.crm_partner_on_phone(p_phone) is not null
    or exists (select 1 from public.crm_broker_marks m where m.phone = p_phone)
    or exists (select 1 from public.crm_brokers b where public.normalize_mobile(coalesce(b.phone, '')) = p_phone));
$$;

/** The executive of a city with the fewest open clients, or null. */
create or replace function public.crm_exec_for_city(p_city text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select lower(r.email) from public.admin_roles r
   where r.role = 'calling_executive' and cardinality(r.scopes) > 0
     and (cardinality(r.cities) = 0 or p_city = any (r.cities))
   order by (select count(*) from public.crm_clients c
              where lower(c.assigned_to) = lower(r.email) and c.status not in ('closed_by_us', 'closed_outside')
                and coalesce(c.temperature, '') <> 'ice'), lower(r.email)
   limit 1;
$$;

-- After crm_clients_attribute and before crm_round_robin_owner (triggers run by
-- name). A lead's city often arrives a moment after the lead: one nobody has
-- reached yet moves to an executive of the new city.
create or replace function public.crm_exec_split()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  ph       text := public.normalize_mobile(coalesce(new.phone, ''));
  mismatch boolean := false;
begin
  if coalesce(ph, '') = '' or not (coalesce(new.attributed_to, 'moveazy') = 'moveazy' or coalesce(new.via, '') = 'qr')
     or new.status in ('closed_by_us', 'closed_outside') then return new; end if;
  if tg_op = 'UPDATE' then
    if new.phone is not distinct from old.phone and new.city is not distinct from old.city then return new; end if;
    if coalesce(new.assigned_to, '') <> '' then
      mismatch := new.city is distinct from old.city
        and exists (select 1 from public.admin_roles r where lower(r.email) = lower(new.assigned_to) and r.role = 'calling_executive'
                     and cardinality(r.cities) > 0 and not (new.city = any (r.cities)))
        and not exists (select 1 from public.crm_activities a where a.client_id = new.id and coalesce(a.actor_email, '') not in ('', 'system'));
    end if;
  end if;
  if coalesce(new.assigned_to, '') <> '' and not mismatch then return new; end if;
  if public.crm_is_broker_number(ph) then return new; end if;
  new.assigned_to := coalesce(public.crm_exec_for_city(new.city), '');
  return new;
exception when others then
  -- Never stand between a client and the CRM.
  raise warning 'crm_exec_split(%): %', new.id, sqlerrm;
  return new;
end;
$$;
drop trigger if exists crm_exec_split on public.crm_clients;
create trigger crm_exec_split before insert or update of phone, city on public.crm_clients
  for each row execute function public.crm_exec_split();

create or replace function public.crm_sheet_join()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  ph text := public.normalize_mobile(coalesce(new.phone, ''));
begin
  if tg_op = 'UPDATE' then
    if ph is not distinct from public.normalize_mobile(coalesce(old.phone, '')) then return null; end if;
  end if;
  if coalesce(ph, '') = '' or not (coalesce(new.attributed_to, 'moveazy') = 'moveazy' or coalesce(new.via, '') = 'qr')
     or new.status in ('closed_by_us', 'closed_outside') or public.crm_is_broker_number(ph) then return null; end if;
  insert into public.crm_priority_clients (client_id, added_by) values (new.id, 'auto') on conflict (client_id) do nothing;
  return null;
exception when others then
  raise warning 'crm_sheet_join(%): %', new.id, sqlerrm;
  return null;
end;
$$;
drop trigger if exists crm_sheet_join on public.crm_clients;
create trigger crm_sheet_join after insert or update of phone on public.crm_clients
  for each row execute function public.crm_sheet_join();

-- Once, at launch: everyone still looking. (A later re-run must not bring back
-- someone the team took off the sheet.)
create table if not exists public.crm_sheet_state (id int primary key default 1 check (id = 1), backfilled_at timestamptz);
alter table public.crm_sheet_state enable row level security;
revoke all on public.crm_sheet_state from public, anon, authenticated;
do $do$
begin
  if exists (select 1 from public.crm_sheet_state where backfilled_at is not null) then return; end if;
  insert into public.crm_priority_clients (client_id, added_by)
  select c.id, 'auto' from public.crm_clients c
   where c.status not in ('closed_by_us', 'closed_outside') and coalesce(c.temperature, '') <> 'ice'
     and coalesce(c.lead_type, 'active') <> 'dormant'
     and (coalesce(c.attributed_to, 'moveazy') = 'moveazy' or c.via = 'qr')
     and coalesce(public.normalize_mobile(coalesce(c.phone, '')), '') <> ''
     and not public.crm_is_broker_number(public.normalize_mobile(coalesce(c.phone, '')))
  on conflict (client_id) do nothing;
  insert into public.crm_sheet_state (id, backfilled_at) values (1, now())
  on conflict (id) do update set backfilled_at = excluded.backfilled_at;
end $do$;

/** Who a client can be given to: executives first, then the team. */
create or replace function public.crm_sheet_people()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.crm_sheet_lead() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('email', x.email, 'exec', x.exec, 'cities', x.cities) order by x.exec desc, x.email)
      from (select lower(r.email) as email, true as exec, r.cities from public.admin_roles r where r.role = 'calling_executive'
            union all
            select t.e, false, coalesce((select r.cities from public.admin_roles r where lower(r.email) = t.e), '{}') from public.crm_team_emails() t(e)) x),
    '[]'::jsonb);
end;
$$;

/** Give clients to one person ('' = nobody), or 'split' them evenly across each city's executives. → [{ id, assigned_to }] */
create or replace function public.crm_sheet_assign(p_clients uuid[], p_to text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me  text := lower(coalesce(auth.jwt() ->> 'email', ''));
  who text := lower(trim(coalesce(p_to, '')));
  c   record;
  t   text;
  res jsonb := '[]'::jsonb;
begin
  if not public.crm_sheet_lead() then raise exception 'Only a head can assign clients.' using errcode = '42501'; end if;
  if who not in ('', 'split') and not exists (select 1 from jsonb_array_elements(public.crm_sheet_people()) e where e ->> 'email' = who) then
    raise exception 'That person isn''t on the team.' using errcode = '22023';
  end if;
  for c in select x.id, x.city, x.assigned_to from public.crm_clients x
            where x.id = any (coalesce(p_clients, '{}')) and public.crm_sheet_can(x.id) order by x.created_at, x.id loop
    t := case when who = 'split' then coalesce(public.crm_exec_for_city(c.city), '') else who end;
    if who = 'split' and t = '' then
      raise exception 'No calling executive works in % yet. Add one on the Team page.', c.city using errcode = '22023';
    end if;
    if t <> '' and exists (select 1 from public.admin_roles r where lower(r.email) = t and cardinality(r.cities) > 0 and not (c.city = any (r.cities))) then
      raise exception '% doesn''t work in %.', split_part(t, '@', 1), c.city using errcode = '22023';
    end if;
    if lower(coalesce(c.assigned_to, '')) is distinct from t then
      update public.crm_clients set assigned_to = t, updated_at = now() where id = c.id;
      insert into public.crm_activities (client_id, actor_email, type, body, meta)
      values (c.id, me, 'system', case when t = '' then 'Assigned to nobody' else 'Assigned to ' || t end,
              jsonb_build_object('assigned_to', t, 'from', c.assigned_to));
    end if;
    res := res || jsonb_build_object('id', c.id, 'assigned_to', t);
  end loop;
  return res;
end;
$$;

/* ── Editing a row ─────────────────────────────────────────────────────────── */

/**
 * Change cells of one client. Only the keys given change:
 * { name, localities[], budget_min, budget_max, flat_types[], move_in, office,
 *   remark, next_at (ISO, '' clears), visit_at (ISO, '' clears) }
 * The first requirement saved starts from what the client answered themselves.
 * → { client, requirement }
 */
create or replace function public.crm_sheet_set(p_client uuid, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me  text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c   public.crm_clients;
  r   public.crm_client_requirements;
  nxt timestamptz;
  vis timestamptz;
begin
  if not public.crm_sheet_can(p_client) then raise exception 'That client isn''t yours.' using errcode = '42501'; end if;

  if p ?| array['localities', 'budget_min', 'budget_max', 'flat_types', 'move_in'] then
    insert into public.crm_client_requirements (client_id, localities, budget_min, budget_max, flat_types, must_haves, deal_breakers, occupants, updated_by)
    select cl.id, coalesce(u.localities, '{}'), u.budget_min, u.budget_max, coalesce(u.flat_types, '{}'), coalesce(u.must_haves, '{}'),
           coalesce(u.deal_breakers, '{}'), coalesce(u.occupants, '{}'), me
      from public.crm_clients cl left join public.user_requirements u on u.user_id = cl.user_id
     where cl.id = p_client
    on conflict (client_id) do nothing;
    update public.crm_client_requirements q set
      localities = case when p ? 'localities' then array(select left(trim(x), 80) from jsonb_array_elements_text(p -> 'localities') x where trim(x) <> '') else q.localities end,
      flat_types = case when p ? 'flat_types' then array(select left(trim(x), 40) from jsonb_array_elements_text(p -> 'flat_types') x where trim(x) <> '') else q.flat_types end,
      budget_min = case when p ? 'budget_min' then nullif(p ->> 'budget_min', '')::numeric else q.budget_min end,
      budget_max = case when p ? 'budget_max' then nullif(p ->> 'budget_max', '')::numeric else q.budget_max end,
      move_in    = case when p ? 'move_in' then left(trim(coalesce(p ->> 'move_in', '')), 40) else q.move_in end,
      updated_by = me, updated_at = now()
     where q.client_id = p_client;
  end if;

  if p ? 'next_at' then nxt := nullif(p ->> 'next_at', '')::timestamptz; end if;
  if p ? 'visit_at' then vis := nullif(p ->> 'visit_at', '')::timestamptz; end if;
  if p ?| array['name', 'office', 'remark', 'next_at', 'visit_at'] then
    update public.crm_clients x set
      name              = case when p ? 'name' then left(trim(coalesce(p ->> 'name', '')), 120) else x.name end,
      sheet_office      = case when p ? 'office' then left(trim(coalesce(p ->> 'office', '')), 120) else x.sheet_office end,
      note              = case when p ? 'remark' then left(trim(coalesce(p ->> 'remark', '')), 4000) else x.note end,
      note_by           = case when p ? 'remark' then me else x.note_by end,
      note_at           = case when p ? 'remark' then now() else x.note_at end,
      next_follow_up_at = case when p ? 'next_at' then nxt else x.next_follow_up_at end,
      follow_up_by      = case when p ? 'next_at' then me else x.follow_up_by end,
      follow_up_set_at  = case when p ? 'next_at' then now() else x.follow_up_set_at end,
      sheet_visit_at    = case when p ? 'visit_at' then vis else x.sheet_visit_at end,
      status            = case when vis is not null and x.status in ('fresh', 'dnp', 'shared', 'need_inventory') then 'visit_pending' else x.status end,
      updated_at        = now()
     where x.id = p_client;
  end if;
  if p ? 'remark' and trim(coalesce(p ->> 'remark', '')) <> '' then
    insert into public.crm_activities (client_id, actor_email, type, body) values (p_client, me, 'note', left(trim(p ->> 'remark'), 4000));
  end if;
  if p ? 'visit_at' then
    insert into public.crm_activities (client_id, actor_email, type, body, meta)
    values (p_client, me, case when vis is null then 'note' else 'visit' end,
            case when vis is null then 'Visit time removed' else 'Visit set for ' || to_char(vis at time zone 'Asia/Kolkata', 'DD Mon, HH12:MI AM') end,
            jsonb_build_object('visit_at', vis, 'sheet', true));
  end if;

  select * into c from public.crm_clients where id = p_client;
  select * into r from public.crm_client_requirements where client_id = p_client;
  return jsonb_build_object('client', to_jsonb(c), 'requirement', case when r.client_id is not null then to_jsonb(r) end);
end;
$$;

/** 10 in the morning, India, that many days from today. */
create or replace function public.crm_sheet_day(p_days int)
returns timestamptz
language sql
stable
set search_path = public
as $$
  select (((now() at time zone 'Asia/Kolkata')::date + p_days) + time '10:00') at time zone 'Asia/Kolkata';
$$;

/**
 * Choose a status on the sheet. Closed by us needs its details, so the sheet
 * opens the CRM's own close form for that one. A follow-up already set for
 * later than today is kept. → the client row.
 */
create or replace function public.crm_sheet_status(p_client uuid, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me   text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c    public.crm_clients;
  ends boolean := p_status in ('not_interested', 'found_elsewhere');
  oc   text := case when p_status in ('not_picked', 'talked', 'flats_shared', 'visit_booked', 'not_interested', 'found_elsewhere') then p_status end;
  days int := case p_status when 'talked' then 2 when 'new' then null else 1 end;
  body jsonb := '{}'::jsonb;
  lbl  text := case p_status when 'new' then 'New' when 'visit_done' then 'Visit done' when 'negotiating' then 'Negotiating' when 'token_paid' then 'Token paid' end;
begin
  if not public.crm_sheet_can(p_client) then raise exception 'That client isn''t yours.' using errcode = '42501'; end if;
  if coalesce(p_status, '') not in ('new', 'not_picked', 'talked', 'flats_shared', 'visit_booked', 'visit_done', 'negotiating', 'token_paid', 'not_interested', 'found_elsewhere') then
    raise exception 'Unknown status.' using errcode = '22023';
  end if;
  select * into c from public.crm_clients where id = p_client for update;
  if c.status = 'closed_by_us' then raise exception 'This client is closed by us. Reopen them from their record first.' using errcode = '22023'; end if;

  -- Picked up again: back in the search.
  if not ends and (c.status = 'closed_outside' or c.temperature = 'ice') then
    update public.crm_clients set status = case when status = 'closed_outside' then 'fresh' else status end,
           temperature = nullif(temperature, 'ice'), closed_at = null, closed_reason = '', updated_at = now()
     where id = p_client returning * into c;
  end if;

  if days is not null and not ends
     and (c.next_follow_up_at is null or c.next_follow_up_at < (((now() at time zone 'Asia/Kolkata')::date + 1)::timestamp at time zone 'Asia/Kolkata')) then
    body := jsonb_build_object('next_at', public.crm_sheet_day(days));
  end if;

  if oc is not null then
    perform public.crm_follow_up_save(p_client, body || jsonb_build_object('outcome', oc));
  else
    update public.crm_clients set
      status = case when p_status = 'new' then 'fresh' when status in ('fresh', 'dnp', 'shared', 'need_inventory') then 'visit_pending' else status end,
      next_follow_up_at = coalesce((body ->> 'next_at')::timestamptz, next_follow_up_at), updated_at = now()
     where id = p_client;
    insert into public.crm_activities (client_id, actor_email, type, body, meta)
    values (p_client, me, case when p_status = 'new' then 'system' else 'status' end, 'Status: ' || lbl, jsonb_build_object('sheet_status', p_status));
  end if;
  -- Last, so crm_clients_sheet_follow doesn't clear it.
  update public.crm_clients set sheet_status = case when ends then null else p_status end
   where id = p_client returning * into c;
  return to_jsonb(c);
end;
$$;

/**
 * Flats sent on WhatsApp as one list. p_flats: [{ id, score }] in the order
 * shown; p_token: the link's, made by the app. → { client, sent_at, share_id }
 */
create or replace function public.crm_sheet_send(p_client uuid, p_flats jsonb, p_token text, p_agent text default '')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me    text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c     public.crm_clients;
  flats text[];
  live  int;
  sid   uuid;
  n     int;
begin
  if not public.crm_sheet_can(p_client) then raise exception 'That client isn''t yours.' using errcode = '42501'; end if;
  if coalesce(p_token, '') !~ '^mz[0-9a-f]{24}$' then raise exception 'Bad link.' using errcode = '22023'; end if;
  select array_agg(e.x ->> 'id' order by e.ord) into flats from jsonb_array_elements(coalesce(p_flats, '[]'::jsonb)) with ordinality e(x, ord);
  n := coalesce(cardinality(flats), 0);
  if n < 1 or n > 20 then raise exception 'Pick between 1 and 20 flats.' using errcode = '22023'; end if;
  select count(*) into live from public.inventory i where i.property_id = any (flats) and i.status = 'published';
  if live <> n then
    raise exception 'One of those flats was just rented out. Take it out and send again.' using errcode = '22023';
  end if;
  select * into c from public.crm_clients where id = p_client for update;
  if c.status in ('closed_by_us', 'closed_outside') then raise exception 'This client is closed.' using errcode = '22023'; end if;

  insert into public.crm_curated_shares (client_id, token, property_ids, shared_by, agent_name, status, sent_at)
  values (p_client, p_token, flats, me, left(coalesce(p_agent, ''), 80), 'sent', now()) returning id into sid;

  insert into public.crm_shortlists as s (client_id, property_id, status, score_at_share, shared_by, shared_at, curated_share_id)
  select p_client, e.x ->> 'id', 'shared', nullif(e.x ->> 'score', '')::numeric::int, me, now(), sid from jsonb_array_elements(p_flats) e(x)
  on conflict (client_id, property_id) do update set
    -- What they already said about a flat stands.
    status = case when s.status in ('liked', 'visited', 'visit_scheduled') then s.status else 'shared' end,
    score_at_share = excluded.score_at_share, shared_by = excluded.shared_by, shared_at = excluded.shared_at, curated_share_id = excluded.curated_share_id;

  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (p_client, me, 'whatsapp', format('Shared %s flat%s on WhatsApp', n, case when n = 1 then '' else 's' end),
          jsonb_build_object('property_ids', to_jsonb(flats), 'curated_share_id', sid, 'sheet', true));
  perform public.crm_lead_activate(p_client, 'shortlist');

  update public.crm_clients x set
    status = case when x.status in ('fresh', 'dnp', 'need_inventory') then 'shared' else x.status end,
    temperature = nullif(x.temperature, 'ice'),
    sheet_status = case when x.sheet_status in ('visit_booked', 'visit_done', 'negotiating', 'token_paid') then x.sheet_status
                        when x.status = 'visit_pending' then null else 'flats_shared' end,
    next_follow_up_at = public.crm_sheet_day(1), follow_up_by = me, follow_up_set_at = now(), updated_at = now()
   where x.id = p_client returning * into c;
  return jsonb_build_object('client', to_jsonb(c), 'sent_at', now(), 'share_id', sid);
end;
$$;

/**
 * A client typed on the sheet: { name, phone, city, localities[], budget_min, budget_max, flat_types[] }.
 * A number already in the CRM is that client, never a second one.
 * → { client, requirement, existed }
 */
create or replace function public.crm_sheet_add(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me   text := lower(coalesce(auth.jwt() ->> 'email', ''));
  ex   boolean := public.crm_is_calling_exec();
  ph   text := coalesce(public.normalize_mobile(coalesce(p ->> 'phone', '')), '');
  cty  text := coalesce(nullif(public.normalize_city(p ->> 'city'), ''), 'Bengaluru');
  c    public.crm_clients;
  was  boolean := false;
  need jsonb;
begin
  if not ex and not public.crm_sheet_lead() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if ph = '' then raise exception 'Enter a 10-digit mobile number.' using errcode = '22023'; end if;
  if not public.crm_city_ok(cty) then raise exception 'You don''t work in %.', cty using errcode = '42501'; end if;

  select * into c from public.crm_clients x where public.normalize_mobile(coalesce(x.phone, '')) = ph
   order by (coalesce(x.attributed_to, 'moveazy') = 'moveazy' or coalesce(x.via, '') = 'qr') desc, x.created_at limit 1 for update;
  if c.id is not null then
    was := true;
    if not (coalesce(c.attributed_to, 'moveazy') = 'moveazy' or coalesce(c.via, '') = 'qr') then
      raise exception 'That number is a broker partner''s own tenant.' using errcode = '22023';
    end if;
    if not public.crm_city_ok(c.city) then raise exception 'That client is already with the % team.', c.city using errcode = '22023'; end if;
    if c.status in ('closed_by_us', 'closed_outside') then
      raise exception 'That client is already in the CRM as closed. Ask a head to reopen them.' using errcode = '22023';
    end if;
    if ex and coalesce(c.assigned_to, '') <> '' and lower(c.assigned_to) <> me then
      raise exception 'That client is already with %.', split_part(c.assigned_to, '@', 1) using errcode = '22023';
    end if;
    if ex and coalesce(c.assigned_to, '') = '' then update public.crm_clients set assigned_to = me where id = c.id; end if;
  else
    insert into public.crm_clients (name, phone, source, status, city, assigned_to)
    values (left(trim(coalesce(p ->> 'name', '')), 120), ph, 'manual', 'fresh', cty, case when ex then me else '' end) returning * into c;
    if not (coalesce(c.attributed_to, 'moveazy') = 'moveazy' or coalesce(c.via, '') = 'qr') then
      raise exception 'That number is a broker partner''s own tenant.' using errcode = '22023';
    end if;
    insert into public.crm_activities (client_id, actor_email, type, body) values (c.id, me, 'system', 'Client added on Priority closures');
  end if;
  perform public.crm_lead_activate(c.id, 'added by the team');
  insert into public.crm_priority_clients (client_id, added_by) values (c.id, me)
  on conflict (client_id) do update set active_from = least(public.crm_priority_clients.active_from, now());

  need := coalesce((select jsonb_object_agg(e.k, e.v) from jsonb_each(p) e(k, v)
                     where e.k in ('localities', 'budget_min', 'budget_max', 'flat_types')
                       and e.v not in ('null'::jsonb, '""'::jsonb, '[]'::jsonb)), '{}'::jsonb);
  if coalesce(c.name, '') = '' and trim(coalesce(p ->> 'name', '')) <> '' then need := need || jsonb_build_object('name', p -> 'name'); end if;
  return public.crm_sheet_set(c.id, need) || jsonb_build_object('existed', was);
end;
$$;

/* ── Hot picks ─────────────────────────────────────────────────────────────── */

create table if not exists public.crm_hot_picks (
  property_id text primary key references public.inventory (property_id) on delete cascade,
  added_by    text not null default '',
  added_at    timestamptz not null default now()
);
alter table public.crm_hot_picks enable row level security;
revoke all on public.crm_hot_picks from public, anon, authenticated;
grant select on public.crm_hot_picks to authenticated;
drop policy if exists "sheet reads hot picks" on public.crm_hot_picks;
create policy "sheet reads hot picks" on public.crm_hot_picks for select to authenticated
  using ((select public.is_crm_staff()) or (select public.crm_is_calling_exec()));

create or replace function public.crm_hot_pick_set(p_property text, p_on boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  i  record;
begin
  if not public.crm_is_calling_exec() and not public.crm_sheet_lead() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select x.city, x.status into i from public.inventory x where x.property_id = p_property;
  if not found then raise exception 'No such flat.' using errcode = 'P0002'; end if;
  if not public.crm_city_ok(i.city) then raise exception 'You don''t work in %.', i.city using errcode = '42501'; end if;
  if p_on then
    if i.status <> 'published' then raise exception 'That flat isn''t live any more.' using errcode = '22023'; end if;
    insert into public.crm_hot_picks (property_id, added_by) values (p_property, me) on conflict do nothing;
  else
    delete from public.crm_hot_picks where property_id = p_property;
  end if;
  perform public.crm_head_log(case when p_on then 'hot_pick_added' else 'hot_pick_removed' end, 'flat', p_property,
                              public.crm_head_flat_label(p_property), '{}'::jsonb, i.city);
end;
$$;

create or replace function public.crm_hot_pick_gone()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.crm_hot_picks where property_id = new.property_id;
  return null;
end;
$$;
drop trigger if exists crm_hot_pick_gone on public.inventory;
create trigger crm_hot_pick_gone after update of status on public.inventory
  for each row when (old.status = 'published' and new.status is distinct from 'published') execute function public.crm_hot_pick_gone();

/* ── Extra columns ─────────────────────────────────────────────────────────── */

create table if not exists public.crm_sheet_columns (
  id         uuid primary key default gen_random_uuid(),
  label      text not null check (length(label) between 1 and 40),
  sort       int not null default 0,
  created_by text not null default '',
  created_at timestamptz not null default now(),
  removed_at timestamptz              -- what was typed under it is kept
);
create table if not exists public.crm_sheet_cells (
  client_id  uuid not null references public.crm_clients (id) on delete cascade,
  column_id  uuid not null references public.crm_sheet_columns (id) on delete cascade,
  value      text not null default '',
  updated_by text not null default '',
  updated_at timestamptz not null default now(),
  primary key (client_id, column_id)
);
alter table public.crm_sheet_columns enable row level security;
alter table public.crm_sheet_cells enable row level security;
revoke all on public.crm_sheet_columns, public.crm_sheet_cells from public, anon, authenticated;
grant select on public.crm_sheet_columns, public.crm_sheet_cells to authenticated;
drop policy if exists "sheet reads columns" on public.crm_sheet_columns;
create policy "sheet reads columns" on public.crm_sheet_columns for select to authenticated
  using ((select public.is_crm_staff()) or (select public.crm_is_calling_exec()));
drop policy if exists "sheet reads cells" on public.crm_sheet_cells;
create policy "sheet reads cells" on public.crm_sheet_cells for select to authenticated
  using ((select public.is_crm_staff()) or client_id in (select public.crm_exec_client_ids()));

/** Add (no id), rename (id, label) or remove (id, p_remove) a column. → the columns, in order. */
create or replace function public.crm_sheet_column_save(p_id uuid, p_label text, p_remove boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  lb text := left(trim(coalesce(p_label, '')), 40);
begin
  if not public.crm_sheet_lead() then raise exception 'Only a head can change the columns.' using errcode = '42501'; end if;
  if p_id is not null and p_remove then
    update public.crm_sheet_columns set removed_at = now() where id = p_id;
  else
    if lb = '' then raise exception 'Give the column a name.' using errcode = '22023'; end if;
    if exists (select 1 from public.crm_sheet_columns where removed_at is null and lower(label) = lower(lb) and id is distinct from p_id) then
      raise exception 'There is already a column called %.', lb using errcode = '22023';
    end if;
    if p_id is null then
      if (select count(*) from public.crm_sheet_columns where removed_at is null) >= 30 then
        raise exception 'That''s the most columns the sheet can have.' using errcode = '22023';
      end if;
      insert into public.crm_sheet_columns (label, sort, created_by)
      values (lb, (select coalesce(max(sort), 0) + 1 from public.crm_sheet_columns), lower(coalesce(auth.jwt() ->> 'email', '')));
    else
      update public.crm_sheet_columns set label = lb where id = p_id and removed_at is null;
    end if;
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'label', label) order by sort) from public.crm_sheet_columns where removed_at is null), '[]'::jsonb);
end;
$$;

create or replace function public.crm_sheet_cell_set(p_client uuid, p_column uuid, p_value text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.crm_sheet_can(p_client) then raise exception 'That client isn''t yours.' using errcode = '42501'; end if;
  if not exists (select 1 from public.crm_sheet_columns where id = p_column and removed_at is null) then
    raise exception 'That column was removed. Reload the sheet.' using errcode = 'P0002';
  end if;
  insert into public.crm_sheet_cells (client_id, column_id, value, updated_by)
  values (p_client, p_column, left(trim(coalesce(p_value, '')), 1000), lower(coalesce(auth.jwt() ->> 'email', '')))
  on conflict (client_id, column_id) do update set value = excluded.value, updated_by = excluded.updated_by, updated_at = now();
end;
$$;

/* ── Who may call what ─────────────────────────────────────────────────────── */

do $do$
declare
  f text;
begin
  foreach f in array array[
    'public.crm_is_broker_number(text)', 'public.crm_exec_for_city(text)', 'public.crm_exec_split()', 'public.crm_sheet_join()',
    'public.crm_clients_sheet_follow()', 'public.crm_hot_pick_gone()', 'public.crm_team_emails()', 'public.crm_sheet_day(int)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  -- (The small yes/no and id helpers are called by the policies, as the signed-in user.)
  foreach f in array array[
    'public.crm_is_calling_exec()', 'public.crm_exec_client_ids()', 'public.crm_exec_user_ids()', 'public.crm_exec_mine(uuid)',
    'public.crm_sheet_lead()', 'public.crm_sheet_can(uuid)', 'public.crm_exec_flats()', 'public.crm_sheet_people()',
    'public.crm_sheet_assign(uuid[], text)', 'public.crm_sheet_set(uuid, jsonb)', 'public.crm_sheet_status(uuid, text)',
    'public.crm_sheet_send(uuid, jsonb, text, text)', 'public.crm_sheet_add(jsonb)', 'public.crm_hot_pick_set(text, boolean)',
    'public.crm_sheet_column_save(uuid, text, boolean)', 'public.crm_sheet_cell_set(uuid, uuid, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $do$;

notify pgrst, 'reload schema';

commit;
