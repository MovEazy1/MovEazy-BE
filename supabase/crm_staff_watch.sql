-- ════════════════════════════════════════════════════════════════════════════
-- Staff activity: what every person in the CRM did, warnings, and Restrict.
--
--   log       crm_staff_activity (city_inventory_head.sql) now takes every staff
--             member, not only heads: each change (the same triggers), records
--             and pages opened, numbers shown, calls and WhatsApps tapped, CRM
--             opened (device, place). The super admin's own work isn't logged.
--   numbers   the CRM hides every number from staff until it is tapped; each tap
--             comes through crm_log_number, which finds whose number it is.
--   warnings  crm_staff_warnings, one per person, kind and day, each with a CRM
--             notification: many records opened in an hour / a day, late night,
--             a new device or place (at once); opened but not worked (next 9:30).
--   restrict  the person's admin_roles row (and any admin_allowlist or
--             marketing_access row) moves to crm_staff_restricted, so every
--             check in the database refuses them from the next request. Putting
--             it back restores exactly what they had. Their clients stay theirs.
--
-- Only the super admin reads any of it. Idempotent. Run after
-- city_inventory_head.sql and crm_priority_sheet.sql, and again after re-running
-- city_inventory_head.sql (this file widens its log functions).
-- ════════════════════════════════════════════════════════════════════════════

begin;

/** Staff whose work is logged: everyone on the team but the super admin. */
create or replace function public.crm_is_watched_staff()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select not public.is_super_admin()
     and exists (select 1 from public.admin_roles r
                  where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', '')) and cardinality(r.scopes) > 0);
$$;

-- The head's log and its triggers, for everyone.
do $do$
declare
  fn  text;
  def text;
begin
  foreach fn in array array['crm_head_log', 'crm_head_audit'] loop
    select pg_get_functiondef(p.oid) into def from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = fn;
    if def is null then raise exception 'crm_staff_watch: % is missing (run city_inventory_head.sql)', fn; end if;
    continue when position('public.crm_is_watched_staff()' in def) > 0;
    if position('public.crm_is_inventory_head()' in def) = 0 then raise exception 'crm_staff_watch: the guard of % is not what this file expects', fn; end if;
    execute replace(def, 'public.crm_is_inventory_head()', 'public.crm_is_watched_staff()');
  end loop;
end $do$;

/* ── Tables ────────────────────────────────────────────────────────────────── */

create table if not exists public.crm_staff_limits (
  id         int primary key default 1 check (id = 1),
  per_hour   int not null default 50 check (per_hour between 5 and 5000),
  per_day    int not null default 100 check (per_day between 5 and 10000),
  no_work    int not null default 20 check (no_work between 5 and 5000),   -- looked at at least this many, worked on under a fifth
  night_from int not null default 22 check (night_from between 0 and 23),
  night_to   int not null default 7 check (night_to between 0 and 23)
);
insert into public.crm_staff_limits (id) values (1) on conflict (id) do nothing;

create table if not exists public.crm_staff_warnings (
  id      bigint generated always as identity primary key,
  at      timestamptz not null default now(),
  day     date not null,
  actor   text not null,
  kind    text not null,
  title   text not null,
  seen_at timestamptz,
  unique (actor, kind, day)
);

create table if not exists public.crm_staff_seen_from (
  actor    text not null,
  what     text not null check (what in ('device', 'place')),
  value    text not null,
  label    text not null default '',
  first_at timestamptz not null default now(),
  last_at  timestamptz not null default now(),
  primary key (actor, what, value)
);

create table if not exists public.crm_staff_restricted (
  email     text primary key,
  role_row  jsonb not null,
  allowlist jsonb not null default '[]'::jsonb,
  marketing jsonb not null default '[]'::jsonb,
  reason    text not null default '',
  at        timestamptz not null default now()
);

create table if not exists public.crm_staff_watch_state (id int primary key default 1 check (id = 1), backfilled_at timestamptz);

do $$
declare
  t text;
begin
  foreach t in array array['crm_staff_limits', 'crm_staff_warnings', 'crm_staff_seen_from', 'crm_staff_restricted', 'crm_staff_watch_state'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
    execute format('drop policy if exists "super admin reads" on public.%I', t);
    execute format('create policy "super admin reads" on public.%I for select to authenticated using (public.is_super_admin())', t);
    execute format('grant select on public.%I to authenticated', t);
  end loop;
end $$;

/* ── Warnings ──────────────────────────────────────────────────────────────── */

/** One per person, kind and day; a CRM notification with the first. */
create or replace function public.crm_staff_warn(p_actor text, p_kind text, p_day date, p_title text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.crm_staff_warnings (actor, kind, day, title) values (lower(p_actor), p_kind, p_day, p_title)
  on conflict (actor, kind, day) do nothing;
  if not found then return; end if;
  insert into public.crm_notifications (for_email, type, title, body, actor_email)
  values ('yatharth200018@gmail.com', 'staff_warning', 'Check ' || split_part(p_actor, '@', 1) || ': ' || p_title,
          p_actor || '. See CRM → Staff activity.', lower(p_actor));
end;
$$;

create or replace function public.crm_staff_activity_check()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  l    public.crm_staff_limits;
  ist  timestamp := new.at at time zone 'Asia/Kolkata';
  h    int := extract(hour from new.at at time zone 'Asia/Kolkata');
  n    int;
  late boolean;
begin
  if new.at < now() - interval '5 minutes' or new.kind like 'access_%' then return null; end if;
  select * into l from public.crm_staff_limits where id = 1;
  late := case when l.night_from > l.night_to then h >= l.night_from or h < l.night_to
               else h >= l.night_from and h < l.night_to end;
  if late then
    -- One per night: the hours after midnight belong to the evening before.
    perform public.crm_staff_warn(new.actor, 'night', (ist - make_interval(hours => l.night_to))::date,
      'used the CRM at ' || to_char(ist, 'FMHH12:MI AM'));
  end if;
  if new.kind in ('view_client', 'view_partner', 'show_number') then
    select count(distinct a.entity_id) into n from public.crm_staff_activity a
     where lower(a.actor) = lower(new.actor) and a.kind in ('view_client', 'view_partner', 'show_number') and a.at > now() - interval '1 hour';
    if n >= l.per_hour then
      perform public.crm_staff_warn(new.actor, 'many_hour', ist::date, 'opened ' || n || ' records or numbers in one hour');
    end if;
    select count(distinct a.entity_id) into n from public.crm_staff_activity a
     where lower(a.actor) = lower(new.actor) and a.kind in ('view_client', 'view_partner', 'show_number')
       and a.at >= (ist::date::timestamp at time zone 'Asia/Kolkata');
    if n >= l.per_day then
      perform public.crm_staff_warn(new.actor, 'many_day', ist::date, 'opened ' || n || ' records or numbers in one day');
    end if;
  end if;
  return null;
exception when others then
  raise warning 'crm_staff_activity_check: %', sqlerrm;
  return null;
end;
$$;
drop trigger if exists crm_staff_activity_check on public.crm_staff_activity;
create trigger crm_staff_activity_check after insert on public.crm_staff_activity
  for each row execute function public.crm_staff_activity_check();

/* ── What the browser tells us ─────────────────────────────────────────────── */

/** A record or page opened. The same one again within 10 minutes is written once. */
create or replace function public.crm_log_view(p_kind text, p_entity text, p_id text, p_label text default '',
                                               p_detail jsonb default '{}'::jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c  text := '';
begin
  if not public.crm_is_watched_staff() then return; end if;
  if p_kind not in ('view_client', 'view_partner', 'view_flat', 'view_request', 'view_page', 'call_client', 'whatsapp_client',
                    'call_partner', 'whatsapp_partner') then
    raise exception 'Unknown action.' using errcode = '22023';
  end if;
  if exists (select 1 from public.crm_staff_activity a
              where lower(a.actor) = me and a.kind = p_kind and a.entity_id = left(coalesce(p_id, ''), 200)
                and a.at > now() - interval '10 minutes') then
    return;
  end if;
  if p_entity = 'client' then
    begin
      select cl.city into c from public.crm_clients cl where cl.id = p_id::uuid;
    exception when others then c := '';
    end;
  elsif p_entity = 'flat' then
    select i.city into c from public.inventory i where i.property_id = p_id;
  end if;
  perform public.crm_head_log(p_kind, p_entity, left(p_id, 200), p_label,
    case when length(p_detail::text) < 2000 then p_detail else '{}'::jsonb end, coalesce(c, ''));
end;
$$;

/** Whose number is this? { entity, id, label, city }. Internal. */
create or replace function public.crm_number_owner(p_phone text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  ten   text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  whose jsonb;
begin
  select jsonb_build_object('entity', 'client', 'id', c.id::text, 'label', coalesce(nullif(c.name, ''), 'Client with no name'), 'city', c.city) into whose
    from public.crm_clients c where right(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g'), 10) = ten limit 1;
  if whose is not null then return whose; end if;
  select jsonb_build_object('entity', 'partner', 'id', b.user_id::text, 'label', coalesce(nullif(b.name, ''), 'Partner') || ' (partner)', 'city', b.city) into whose
    from public.broker_partners b where right(regexp_replace(coalesce(b.phone, ''), '\D', '', 'g'), 10) = ten limit 1;
  if whose is not null then return whose; end if;
  select jsonb_build_object('entity', 'broker', 'id', b.id::text, 'label', coalesce(nullif(b.name, ''), 'Broker') || ' (broker)', 'city', '') into whose
    from public.crm_brokers b where right(regexp_replace(coalesce(b.phone, ''), '\D', '', 'g'), 10) = ten limit 1;
  if whose is not null then return whose; end if;
  select jsonb_build_object('entity', 'flat', 'id', i.property_id,
                            'label', 'Contact for ' || coalesce(nullif(public.crm_head_flat_label(i.property_id), ''), i.property_id), 'city', i.city) into whose
    from public.inventory i where right(regexp_replace(coalesce(i.phone, ''), '\D', '', 'g'), 10) = ten limit 1;
  return coalesce(whose, jsonb_build_object('entity', 'number', 'id', ten, 'label', 'Another number', 'city', ''));
end;
$$;

/** A hidden number shown, or called / messaged from a link. */
create or replace function public.crm_log_number(p_kind text, p_phone text, p_page text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me  text := lower(coalesce(auth.jwt() ->> 'email', ''));
  ten text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10);
  w   jsonb;
begin
  if not public.crm_is_watched_staff() or length(ten) < 8 then return; end if;
  if p_kind not in ('show_number', 'call_number', 'whatsapp_number') then raise exception 'Unknown action.' using errcode = '22023'; end if;
  if exists (select 1 from public.crm_staff_activity a
              where lower(a.actor) = me and a.kind = p_kind and a.detail ->> 'phone' = ten and a.at > now() - interval '10 minutes') then
    return;
  end if;
  w := public.crm_number_owner(ten);
  perform public.crm_head_log(p_kind, w ->> 'entity', w ->> 'id', w ->> 'label',
    jsonb_build_object('phone', ten, 'page', left(coalesce(p_page, ''), 120)), w ->> 'city');
end;
$$;

/** The CRM opened: from which device and place. Warns when either is new for this person. */
create or replace function public.crm_staff_session(p_device text, p_agent text default '', p_place text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  me    text := lower(coalesce(auth.jwt() ->> 'email', ''));
  dev   text := left(coalesce(p_device, ''), 60);
  agent text := left(coalesce(nullif(p_agent, ''), 'Unknown device'), 80);
  place text := left(trim(coalesce(p_place, '')), 80);
  ip    text := '';
  today date := (now() at time zone 'Asia/Kolkata')::date;
  x     record;
  had   boolean;
begin
  if not public.crm_is_watched_staff() or dev = '' then return; end if;
  begin
    ip := trim(split_part(coalesce(current_setting('request.headers', true)::jsonb ->> 'x-forwarded-for', ''), ',', 1));
  exception when others then ip := '';
  end;
  for x in select * from (values ('device', dev, agent), ('place', place, place)) v(what, val, lbl) where v.val <> '' loop
    had := exists (select 1 from public.crm_staff_seen_from s where s.actor = me and s.what = x.what);
    insert into public.crm_staff_seen_from (actor, what, value, label) values (me, x.what, x.val, x.lbl)
    on conflict (actor, what, value) do nothing;
    if not found then
      update public.crm_staff_seen_from s set last_at = now(), label = x.lbl where s.actor = me and s.what = x.what and s.value = x.val;
    elsif had then
      perform public.crm_staff_warn(me, 'new_' || x.what, today,
        case x.what when 'device' then 'opened the CRM on a new device (' || x.lbl || ')' else 'opened the CRM from a new place (' || x.lbl || ')' end);
    end if;
  end loop;
  if exists (select 1 from public.crm_staff_activity a where lower(a.actor) = me and a.kind = 'crm_open' and a.entity_id = dev
              and a.at > now() - interval '30 minutes') then return; end if;
  perform public.crm_head_log('crm_open', 'device', dev, agent, jsonb_build_object('place', place, 'ip', ip), '');
end;
$$;

/* ── Changes to everything else the team works on ──────────────────────────── */

create or replace function public.crm_staff_audit_misc()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  o jsonb;
  n jsonb;
  r jsonb;
  d jsonb := '{}'::jsonb;
begin
  if not public.crm_is_watched_staff() then return null; end if;
  begin
    if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
    if tg_op <> 'DELETE' then n := to_jsonb(new); end if;
    r := coalesce(n, o);
    if tg_op = 'UPDATE' then
      select coalesce(jsonb_object_agg(k.key, jsonb_build_array(left(o ->> k.key, 200), left(n ->> k.key, 200))), '{}'::jsonb) into d
        from jsonb_object_keys(n) k(key)
       where (o -> k.key) is distinct from (n -> k.key) and k.key not in ('updated_at', 'updated_by', 'last_seen_at');
      if d = '{}'::jsonb then return null; end if;
    end if;
    perform public.crm_head_log('record_' || case tg_op when 'INSERT' then 'added' when 'DELETE' then 'deleted' else 'changed' end,
      case when tg_table_name = 'crm_clients' or r ->> 'client_id' is not null then 'client'
           when r ->> 'property_id' is not null then 'flat' else 'record' end,
      coalesce(case when tg_table_name = 'crm_clients' then r ->> 'id' end, r ->> 'client_id', r ->> 'property_id', r ->> 'id', r ->> 'user_id', ''),
      coalesce(nullif(r ->> 'name', ''), nullif(r ->> 'title', ''), nullif(r ->> 'label', ''), ''),
      d || jsonb_build_object('table', tg_table_name), coalesce(r ->> 'city', ''));
  exception when others then
    -- The log must never stop the work it records.
    raise notice 'crm_staff_audit_misc %: %', tg_table_name, sqlerrm;
  end;
  return null;
end;
$$;

do $$
declare
  t text;
begin
  foreach t in array array[
    'crm_settings', 'program_settings', 'program_city_settings', 'partner_program_settings', 'crm_follow_up_settings',
    'crm_brokers', 'crm_broker_marks', 'inventory_brokers', 'inventory_private', 'listing_private', 'property_visit_slots',
    'visit_bookings', 'ad_visit_bookings', 'partner_lead_assignments', 'partner_lead_requests', 'partner_payments', 'referral_payouts',
    'partner_groups', 'partner_group_members', 'partner_group_pending', 'owner_accounts', 'owner_buildings', 'owner_requests',
    'society_accounts', 'society_prospects', 'society_prospect_contacts', 'society_leads', 'areas', 'rent_agreements', 'rent_vendors',
    'guide_profiles', 'guide_area_profiles', 'rental_guide_settings', 'crm_curated_shares', 'crm_deal_shares', 'wa_drafts',
    'wa_marked_numbers', 'site_contact_messages', 'building_tenant_tracks', 'crm_sheet_cells', 'crm_sheet_columns'] loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('drop trigger if exists zz_crm_staff_audit on public.%I', t);
    execute format('create trigger zz_crm_staff_audit after insert or update or delete on public.%I
                    for each row execute function public.crm_staff_audit_misc()', t);
  end loop;
  -- The main tables already log adds and edits; a delete is logged here.
  foreach t in array array['crm_clients', 'inventory', 'broker_partners'] loop
    execute format('drop trigger if exists zz_crm_staff_delete on public.%I', t);
    execute format('create trigger zz_crm_staff_delete after delete on public.%I
                    for each row execute function public.crm_staff_audit_misc()', t);
  end loop;
end $$;

/* ── Restrict and reactivate ───────────────────────────────────────────────── */

create or replace function public.crm_staff_restrict(p_email text, p_reason text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  e   text := lower(trim(coalesce(p_email, '')));
  why text := left(trim(coalesce(p_reason, '')), 300);
  r   jsonb;
  al  jsonb := '[]'::jsonb;
  mk  jsonb := '[]'::jsonb;
begin
  if not public.is_super_admin() then raise exception 'Only the super admin can do this.' using errcode = '42501'; end if;
  if e = lower(coalesce(auth.jwt() ->> 'email', '')) then raise exception 'You can''t restrict yourself.' using errcode = '22023'; end if;
  if exists (select 1 from public.crm_staff_restricted s where s.email = e) then return; end if;
  select to_jsonb(a) into r from public.admin_roles a where lower(a.email) = e;
  if r is null then raise exception 'That email isn''t on the team.' using errcode = '22023'; end if;
  if to_regclass('public.admin_allowlist') is not null then
    execute 'select coalesce(jsonb_agg(to_jsonb(a)), ''[]'') from public.admin_allowlist a where lower(a.email) = $1' into al using e;
    execute 'delete from public.admin_allowlist where lower(email) = $1' using e;
  end if;
  if to_regclass('public.marketing_access') is not null then
    execute 'select coalesce(jsonb_agg(to_jsonb(a)), ''[]'') from public.marketing_access a where lower(a.email) = $1' into mk using e;
    execute 'delete from public.marketing_access where lower(email) = $1' using e;
  end if;
  delete from public.admin_roles where lower(email) = e;
  insert into public.crm_staff_restricted (email, role_row, allowlist, marketing, reason) values (e, r, al, mk, why);
  insert into public.crm_staff_activity (actor, kind, entity, entity_id, label, detail)
  values (e, 'access_restricted', 'staff', e, 'You restricted their access', jsonb_build_object('reason', why));
end;
$$;

create or replace function public.crm_staff_reactivate(p_email text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  e text := lower(trim(coalesce(p_email, '')));
  s public.crm_staff_restricted;
begin
  if not public.is_super_admin() then raise exception 'Only the super admin can do this.' using errcode = '42501'; end if;
  delete from public.crm_staff_restricted where email = e returning * into s;
  if s.email is null then raise exception 'That email isn''t restricted.' using errcode = '22023'; end if;
  insert into public.admin_roles select * from jsonb_populate_record(null::public.admin_roles, s.role_row);
  if jsonb_array_length(s.allowlist) > 0 then
    execute 'insert into public.admin_allowlist select * from jsonb_populate_recordset(null::public.admin_allowlist, $1)' using s.allowlist;
  end if;
  if jsonb_array_length(s.marketing) > 0 then
    execute 'insert into public.marketing_access select * from jsonb_populate_recordset(null::public.marketing_access, $1)' using s.marketing;
  end if;
  insert into public.crm_staff_activity (actor, kind, entity, entity_id, label) values (e, 'access_restored', 'staff', e, 'You gave their access back');
end;
$$;

/** A restricted email can't be added back by a side door. */
create or replace function public.crm_staff_restricted_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.crm_staff_restricted s where s.email = lower(new.email)) then
    raise exception 'This email is restricted. Reactivate it in CRM → Staff activity.' using errcode = '42501';
  end if;
  return new;
end;
$$;
do $$
declare
  t text;
begin
  foreach t in array array['admin_roles', 'admin_allowlist', 'marketing_access'] loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('drop trigger if exists crm_staff_restricted_guard on public.%I', t);
    execute format('create trigger crm_staff_restricted_guard before insert or update on public.%I
                    for each row execute function public.crm_staff_restricted_guard()', t);
  end loop;
end $$;

/** 'ok', 'restricted' or 'none', for the CRM's own door. */
create or replace function public.crm_my_access()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select case
    when public.is_super_admin() or public.crm_is_watched_staff() then 'ok'
    when exists (select 1 from public.crm_staff_restricted s where s.email = lower(coalesce(auth.jwt() ->> 'email', ''))) then 'restricted'
    else 'none' end;
$$;

/* ── The super admin's panel ───────────────────────────────────────────────── */

/** Per person between two days (IST, inclusive). Also used by the 9:30 summary. Internal. */
create or replace function public.crm_staff_counts(p_from date, p_to date)
returns table (actor text, opened int, numbers int, calls int, whatsapps int, changes int, shared int, looked int, worked int, lines int, last_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  with a as (
    select lower(x.actor) who, x.kind, x.entity, x.entity_id, x.detail, x.at from public.crm_staff_activity x
     where x.at >= (p_from::timestamp at time zone 'Asia/Kolkata') and x.at < ((p_to + 1)::timestamp at time zone 'Asia/Kolkata')
       and x.kind not like 'access_%'
  ), done as (
    select distinct a.who, a.entity_id from a
     where a.entity = 'client' and a.kind in ('client_action', 'client_updated', 'requirement_edited', 'flat_shared', 'flat_picked', 'flat_reaction',
                                             'priority_added', 'call_client', 'whatsapp_client', 'call_number', 'whatsapp_number')
  )
  select a.who,
         (count(distinct a.entity_id) filter (where a.kind in ('view_client', 'view_partner')))::int,
         (count(distinct a.detail ->> 'phone') filter (where a.kind = 'show_number'))::int,
         (count(*) filter (where a.kind in ('call_number', 'call_client', 'call_partner') or (a.kind = 'client_action' and a.detail ->> 'type' = 'call')))::int,
         (count(*) filter (where a.kind in ('whatsapp_number', 'whatsapp_client', 'whatsapp_partner') or (a.kind = 'client_action' and a.detail ->> 'type' = 'whatsapp')))::int,
         (count(*) filter (where a.kind not like 'view_%' and a.kind not in ('crm_open', 'show_number', 'call_number', 'whatsapp_number', 'client_action',
                          'call_client', 'whatsapp_client', 'call_partner', 'whatsapp_partner', 'flat_shared')))::int,
         (count(*) filter (where a.kind = 'flat_shared'))::int,
         (count(distinct a.entity_id) filter (where a.entity = 'client' and a.kind in ('view_client', 'show_number')))::int,
         (count(distinct a.entity_id) filter (where a.entity = 'client' and a.kind in ('view_client', 'show_number') and d.who is not null))::int,
         count(*)::int, max(a.at)
    from a left join done d on d.who = a.who and d.entity_id = a.entity_id
   group by a.who;
$$;

create or replace function public.crm_staff_summary(p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_super_admin() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return jsonb_build_object(
    'limits', (select to_jsonb(l) - 'id' from public.crm_staff_limits l),
    'people', (select coalesce(jsonb_agg(to_jsonb(p) order by (p.restricted_at is not null), p.lines desc, p.email), '[]'::jsonb) from (
      select s.email, s.role, s.cities, s.restricted_at, s.reason,
             coalesce(c.opened, 0) opened, coalesce(c.numbers, 0) numbers, coalesce(c.calls, 0) calls, coalesce(c.whatsapps, 0) whatsapps,
             coalesce(c.changes, 0) changes, coalesce(c.shared, 0) shared, coalesce(c.looked, 0) looked, coalesce(c.worked, 0) worked,
             coalesce(c.lines, 0) lines,
             (select max(a.at) from public.crm_staff_activity a where lower(a.actor) = s.email and a.kind not like 'access_%') last_at,
             (select count(*) from public.crm_staff_warnings w where w.actor = s.email and w.seen_at is null) warnings
        from (
          select lower(r.email) email, r.role, to_jsonb(r.cities) cities, null::timestamptz restricted_at, ''::text reason
            from public.admin_roles r
           where cardinality(r.scopes) > 0 and r.role <> 'super_admin' and lower(r.email) <> lower(coalesce(auth.jwt() ->> 'email', ''))
          union all
          select x.email, x.role_row ->> 'role', coalesce(x.role_row -> 'cities', '[]'::jsonb), x.at, x.reason from public.crm_staff_restricted x
          union all
          select g.who, 'left', '[]'::jsonb, null::timestamptz, '' from (select distinct lower(a.actor) who from public.crm_staff_activity a) g
           where not exists (select 1 from public.admin_roles r where lower(r.email) = g.who)
             and not exists (select 1 from public.crm_staff_restricted x where x.email = g.who)
        ) s left join public.crm_staff_counts(p_from, p_to) c on c.actor = s.email) p),
    'warnings', (select coalesce(jsonb_agg(to_jsonb(w) order by w.at desc), '[]'::jsonb) from (
      select * from public.crm_staff_warnings where seen_at is null order by at desc limit 100) w));
end;
$$;

create or replace function public.crm_staff_warning_seen(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_super_admin() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.crm_staff_warnings set seen_at = now() where id = p_id and seen_at is null;
end;
$$;

create or replace function public.crm_staff_limits_save(p_hour int, p_day int)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_super_admin() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if p_hour is null or p_day is null or p_hour not between 5 and 5000 or p_day not between 5 and 10000 then
    raise exception 'Use a number from 5 up.' using errcode = '22023';
  end if;
  update public.crm_staff_limits set per_hour = p_hour, per_day = p_day where id = 1;
end;
$$;

/* ── The 9:30 summary: everyone, not only heads ────────────────────────────── */

create or replace function public.crm_heads_digest()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  yday   date := (now() at time zone 'Asia/Kolkata')::date - 1;
  enough int;
  x      record;
  line   text;
begin
  select no_work into enough from public.crm_staff_limits where id = 1;
  for x in select * from public.crm_staff_counts(yday, yday) c where c.looked >= enough and c.worked * 5 < c.looked loop
    perform public.crm_staff_warn(x.actor, 'no_work', yday, 'looked at ' || x.looked || ' clients yesterday and worked on only ' || x.worked);
  end loop;
  select string_agg(format('%s: %s records opened · %s numbers shown · %s calls · %s WhatsApps · %s flats shared · %s changes%s',
           split_part(r.email, '@', 1), coalesce(c.opened, 0), coalesce(c.numbers, 0), coalesce(c.calls, 0), coalesce(c.whatsapps, 0),
           coalesce(c.shared, 0), coalesce(c.changes, 0),
           coalesce(' · WARNING: ' || (select string_agg(w.title, '; ' order by w.at) from public.crm_staff_warnings w
                                        where w.actor = lower(r.email) and w.day = yday), '')),
           E'\n' order by coalesce(c.lines, 0) desc, r.email) into line
    from public.admin_roles r left join public.crm_staff_counts(yday, yday) c on c.actor = lower(r.email)
   where cardinality(r.scopes) > 0 and r.role <> 'super_admin' and lower(r.email) <> 'yatharth200018@gmail.com';
  if line is null then return null; end if;
  insert into public.crm_notifications (for_email, type, title, body)
  values ('yatharth200018@gmail.com', 'staff_activity', 'Your team yesterday', line);
  return null;
exception when others then
  raise notice 'crm_heads_digest: %', sqlerrm;
  return null;
end;
$$;

/* ── Once: what the team already did, from the clients' own history ────────── */

do $do$
begin
  if exists (select 1 from public.crm_staff_watch_state where backfilled_at is not null) then return; end if;
  insert into public.crm_staff_activity (at, actor, city, kind, entity, entity_id, label, detail)
  select a.created_at, lower(a.actor_email), coalesce(c.city, ''), 'client_action', 'client', a.client_id::text,
         left(coalesce(nullif(c.name, ''), 'Client with no name'), 300),
         jsonb_build_object('type', a.type, 'body', left(coalesce(a.body, ''), 400), 'meta', coalesce(a.meta, '{}'::jsonb), 'from_history', true)
    from public.crm_activities a
    join public.admin_roles r on lower(r.email) = lower(a.actor_email) and cardinality(r.scopes) > 0 and r.role <> 'super_admin'
    join public.crm_clients c on c.id = a.client_id
   where lower(a.actor_email) <> 'yatharth200018@gmail.com'
     and a.type <> 'partner'
     and a.created_at < coalesce((select min(s.at) from public.crm_staff_activity s where lower(s.actor) = lower(a.actor_email)), now());
  insert into public.crm_staff_watch_state (id, backfilled_at) values (1, now()) on conflict (id) do update set backfilled_at = excluded.backfilled_at;
end $do$;

/* ── Who may call what ─────────────────────────────────────────────────────── */

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.crm_is_watched_staff()', 'public.crm_staff_warn(text, text, date, text)', 'public.crm_staff_activity_check()',
    'public.crm_number_owner(text)', 'public.crm_staff_audit_misc()', 'public.crm_staff_restricted_guard()',
    'public.crm_staff_counts(date, date)', 'public.crm_heads_digest()', 'public.crm_head_log(text, text, text, text, jsonb, text)',
    'public.crm_head_audit()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array[
    'public.crm_log_view(text, text, text, text, jsonb)', 'public.crm_log_number(text, text, text)', 'public.crm_staff_session(text, text, text)',
    'public.crm_staff_restrict(text, text)', 'public.crm_staff_reactivate(text)', 'public.crm_my_access()',
    'public.crm_staff_summary(date, date)', 'public.crm_staff_warning_seen(bigint)', 'public.crm_staff_limits_save(int, int)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

commit;
