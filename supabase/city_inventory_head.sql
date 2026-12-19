-- ─────────────────────────────────────────────────────────────────────────────
-- City Inventory Head — a CRM role (MovEazy-FE lib/adminScopes.js) and what
-- comes with it.
--
--   · The role: admin_roles.role = 'city_inventory_head', cities picked on the
--     Team page. Its scopes (set by the Team page): crm.clients.read.priority,
--     crm.clients.write, crm.requirements.write, crm.properties.read/write/
--     verify, crm.visits.write, crm.templates.use, partners.manage.
--   · Clients: a head reads and changes ONLY clients on Priority closures
--     (crm.clients.read.priority), in their cities (multi_city.sql's
--     restrictive "crm city access" still applies).
--   · Flats: a head adds and edits flats in their cities only, and never
--     deletes one.
--   · Never on the team list (crm_team_emails): no round-robin leads, no
--     follow-up summary, not in "assign to".
--   · Inventory requests to partners (any staff with partners.manage):
--     partner_inventory_requests + _targets. The partner sees the need, never
--     the client. "Add a flat for this" links the flat back; "Don't have one"
--     says so. Open for 7 days, or until closed.
--   · crm_staff_activity: everything a head does — every change by trigger,
--     record views and WhatsApp/call taps through crm_log_view(). Read by the
--     super admin only (CRM → City Inventory Head). Kept forever.
--   · The 9:30 summary: when the day's digest runs, the super admin gets
--     yesterday's counts per head.
--
-- Run AFTER crm_schema.sql, crm_payments.sql, crm_priority.sql,
-- crm_follow_ups.sql, partner_schema.sql, partner_launch.sql,
-- partner_multi_city.sql, multi_city.sql, find_deals.sql. Safe to re-run.
-- ─────────────────────────────────────────────────────────────────────────────

begin;

/* ── Who is a head ─────────────────────────────────────────────────────────── */

create or replace function public.crm_is_inventory_head()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.admin_roles r
                  where lower(r.email) = lower(coalesce(auth.jwt() ->> 'email', ''))
                    and r.role = 'city_inventory_head');
$$;

/** The team that takes leads, summaries and assignments — heads are not on it. */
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

/* ── Clients: priority ones only ───────────────────────────────────────────── */

create or replace function public.crm_client_is_priority(p_client uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.crm_priority_clients p where p.client_id = p_client and p.active_from <= now());
$$;

drop policy if exists "crm read priority clients" on public.crm_clients;
create policy "crm read priority clients" on public.crm_clients for select to authenticated
  using (public.has_admin_scope('crm.clients.read.priority') and public.crm_client_is_priority(id));

drop policy if exists "crm update priority clients" on public.crm_clients;
create policy "crm update priority clients" on public.crm_clients for update to authenticated
  using (public.has_admin_scope('crm.clients.read.priority') and public.has_admin_scope('crm.clients.write')
         and public.crm_client_is_priority(id))
  with check (public.has_admin_scope('crm.clients.write'));

-- A head never deletes a client, even if a scope list says otherwise.
drop policy if exists "crm head no client delete" on public.crm_clients;
create policy "crm head no client delete" on public.crm_clients as restrictive for delete to authenticated
  using (not public.crm_is_inventory_head());

/* ── Flats: their cities, no deleting ──────────────────────────────────────── */

drop policy if exists "inventory head city insert" on public.inventory;
create policy "inventory head city insert" on public.inventory as restrictive for insert to authenticated
  with check (not public.crm_is_inventory_head() or public.crm_city_ok(city));

drop policy if exists "inventory head city update" on public.inventory;
create policy "inventory head city update" on public.inventory as restrictive for update to authenticated
  using (not public.crm_is_inventory_head() or public.crm_city_ok(city))
  with check (not public.crm_is_inventory_head() or public.crm_city_ok(city));

drop policy if exists "inventory head no delete" on public.inventory;
create policy "inventory head no delete" on public.inventory as restrictive for delete to authenticated
  using (not public.crm_is_inventory_head());

/* ── The activity log ──────────────────────────────────────────────────────── */

create table if not exists public.crm_staff_activity (
  id        bigint generated always as identity primary key,
  at        timestamptz not null default now(),
  actor     text not null,
  city      text not null default '',
  kind      text not null,
  entity    text not null default '',   -- flat | client | partner | request | deal
  entity_id text not null default '',
  label     text not null default '',
  detail    jsonb not null default '{}'::jsonb
);
create index if not exists crm_staff_activity_actor_idx on public.crm_staff_activity (lower(actor), at desc);
create index if not exists crm_staff_activity_at_idx on public.crm_staff_activity (at desc);

alter table public.crm_staff_activity enable row level security;
revoke all on public.crm_staff_activity from anon, authenticated;
grant select on public.crm_staff_activity to authenticated;
drop policy if exists "super admin reads staff activity" on public.crm_staff_activity;
create policy "super admin reads staff activity" on public.crm_staff_activity for select to authenticated
  using (public.is_super_admin());

/** Write one line — only when the caller is a head. Internal. */
create or replace function public.crm_head_log(p_kind text, p_entity text, p_id text, p_label text,
                                               p_detail jsonb default '{}'::jsonb, p_city text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.crm_is_inventory_head() then return; end if;
  insert into public.crm_staff_activity (actor, city, kind, entity, entity_id, label, detail)
  values (lower(coalesce(auth.jwt() ->> 'email', '')), coalesce(p_city, ''), p_kind, coalesce(p_entity, ''),
          coalesce(p_id, ''), left(coalesce(p_label, ''), 300), coalesce(p_detail, '{}'::jsonb));
end;
$$;

/** "2 BHK · HSR Layout · ₹35,000" for a flat. */
create or replace function public.crm_head_flat_label(p_flat text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select concat_ws(' · ', nullif(i.flat_type, ''), nullif(i.area, ''),
                   case when coalesce(i.rent, 0) > 0 then '₹' || to_char(i.rent, 'FM99,99,99,999') end)
    from public.inventory i where i.property_id = p_flat;
$$;

create or replace function public.crm_head_client_label(p_client uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(nullif(c.name, ''), nullif(c.phone, ''), 'A client') from public.crm_clients c where c.id = p_client;
$$;

/** What changed between two rows, over the named columns: { col: [old, new] }. */
create or replace function public.crm_head_diff(p_old jsonb, p_new jsonb, p_cols text[])
returns jsonb
language sql
immutable
as $$
  select coalesce(jsonb_object_agg(c, jsonb_build_array(p_old -> c, p_new -> c)), '{}'::jsonb)
    from unnest(p_cols) c
   where (p_old -> c) is distinct from (p_new -> c);
$$;

/**
 * Views and taps the database can't see: a client or partner record opened,
 * a WhatsApp or call button pressed. No-op for anyone but a head; the same
 * view of the same record within 10 minutes is written once.
 */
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
  if not public.crm_is_inventory_head() then return; end if;
  if p_kind not in ('view_client', 'view_partner', 'view_flat', 'view_request', 'call_client', 'whatsapp_client',
                    'call_partner', 'whatsapp_partner') then
    raise exception 'Unknown action.' using errcode = '22023';
  end if;
  if exists (select 1 from public.crm_staff_activity a
              where lower(a.actor) = me and a.kind = p_kind and a.entity_id = coalesce(p_id, '')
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
  perform public.crm_head_log(p_kind, p_entity, p_id, p_label, p_detail, coalesce(c, ''));
end;
$$;

/** One trigger for every table a head touches. */
create or replace function public.crm_head_audit()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  o jsonb;
  n jsonb;
  r jsonb;
  d jsonb;
  cid uuid;
  ccity text;
begin
  -- Everyone else's writes leave at once: one lookup, no subtransaction.
  if not public.crm_is_inventory_head() then return null; end if;
  if tg_op = 'DELETE' and tg_table_name not in ('crm_priority_clients', 'steal_deals', 'day_deals') then return null; end if;
  o := case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end;
  n := case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end;
  r := coalesce(n, o);
  begin

  if tg_table_name in ('crm_clients', 'crm_activities', 'crm_shortlists', 'crm_priority_clients', 'crm_client_requirements') then
    cid := case when tg_table_name = 'crm_clients' then (r ->> 'id')::uuid else (r ->> 'client_id')::uuid end;
    select c.city into ccity from public.crm_clients c where c.id = cid;
  end if;

  case tg_table_name
  when 'inventory' then
    if tg_op = 'INSERT' then
      perform public.crm_head_log('flat_added', 'flat', r ->> 'property_id', public.crm_head_flat_label(r ->> 'property_id'),
        jsonb_build_object('status', r -> 'status'), r ->> 'city');
    elsif tg_op = 'UPDATE' then
      d := public.crm_head_diff(o, n, array['rent', 'deposit', 'maintenance', 'flat_type', 'bedrooms', 'bathrooms', 'furnishing',
             'area', 'city', 'full_address', 'available_from', 'status', 'is_verified', 'title', 'description', 'floor_number',
             'total_floors', 'amenities', 'occupants_allowed', 'gender_pref', 'sold_out_at', 'phone', 'poster_name']);
      if (o -> 'images') is distinct from (n -> 'images') or (o -> 'cover_image_url') is distinct from (n -> 'cover_image_url') then
        d := d || jsonb_build_object('photos', jsonb_build_array(jsonb_array_length(coalesce(o -> 'images', '[]')),
                                                                 jsonb_array_length(coalesce(n -> 'images', '[]'))));
      end if;
      if d = '{}'::jsonb then return null; end if;
      perform public.crm_head_log('flat_edited', 'flat', r ->> 'property_id', public.crm_head_flat_label(r ->> 'property_id'), d, r ->> 'city');
    end if;

  when 'crm_clients' then
    d := public.crm_head_diff(o, n, array['status', 'temperature', 'note', 'next_follow_up_at', 'assigned_to', 'tags', 'name', 'phone', 'city']);
    if d = '{}'::jsonb then return null; end if;
    perform public.crm_head_log('client_updated', 'client', r ->> 'id', public.crm_head_client_label(cid), d, ccity);

  when 'crm_activities' then
    perform public.crm_head_log('client_action', 'client', cid::text, public.crm_head_client_label(cid),
      jsonb_build_object('type', r -> 'type', 'body', left(coalesce(r ->> 'body', ''), 400), 'meta', r -> 'meta'), ccity);

  when 'crm_client_requirements' then
    perform public.crm_head_log('requirement_edited', 'client', cid::text, public.crm_head_client_label(cid),
      case when o is null then '{}'::jsonb else public.crm_head_diff(o, n, array['localities', 'budget_min', 'budget_max', 'flat_types',
           'furnishing', 'move_in', 'must_haves', 'deal_breakers', 'occupants']) end, ccity);

  when 'crm_shortlists' then
    if (n ->> 'shared_at') is not null and (o is null or (o ->> 'shared_at') is null) then
      perform public.crm_head_log('flat_shared', 'client', cid::text, public.crm_head_client_label(cid),
        jsonb_build_object('property_id', r -> 'property_id', 'flat', public.crm_head_flat_label(r ->> 'property_id')), ccity);
    elsif tg_op = 'INSERT' then
      perform public.crm_head_log('flat_picked', 'client', cid::text, public.crm_head_client_label(cid),
        jsonb_build_object('property_id', r -> 'property_id', 'flat', public.crm_head_flat_label(r ->> 'property_id')), ccity);
    elsif (o ->> 'status') is distinct from (n ->> 'status') then
      perform public.crm_head_log('flat_reaction', 'client', cid::text, public.crm_head_client_label(cid),
        jsonb_build_object('property_id', r -> 'property_id', 'status', jsonb_build_array(o -> 'status', n -> 'status')), ccity);
    end if;

  when 'crm_priority_clients' then
    perform public.crm_head_log(case when tg_op = 'DELETE' then 'priority_removed' else 'priority_added' end, 'client', cid::text,
      public.crm_head_client_label(cid), jsonb_build_object('from', r -> 'active_from'), ccity);

  when 'broker_partners' then
    d := public.crm_head_diff(o, n, array['status', 'name', 'phone', 'alt_phone', 'agency', 'city', 'extra_cities']);
    if d = '{}'::jsonb then return null; end if;
    perform public.crm_head_log('partner_updated', 'partner', r ->> 'user_id', coalesce(nullif(r ->> 'name', ''), r ->> 'phone'), d, r ->> 'city');

  when 'partner_entitlements' then
    perform public.crm_head_log('partner_premium', 'partner', r ->> 'user_id',
      (select coalesce(nullif(b.name, ''), b.phone) from public.broker_partners b where b.user_id = (r ->> 'user_id')::uuid),
      jsonb_build_object('tier', r -> 'tier', 'ends_at', r -> 'ends_at', 'op', lower(tg_op)), '');

  when 'steal_deals' then
    perform public.crm_head_log(case when tg_op = 'DELETE' then 'deal_removed' else 'deal_set' end, 'deal', r ->> 'property_id',
      public.crm_head_flat_label(r ->> 'property_id'), jsonb_build_object('kind', 'steal', 'week', r -> 'week_start'),
      (select i.city from public.inventory i where i.property_id = r ->> 'property_id'));

  when 'day_deals' then
    perform public.crm_head_log(case when tg_op = 'DELETE' then 'deal_removed' else 'deal_set' end, 'deal', r ->> 'property_id',
      public.crm_head_flat_label(r ->> 'property_id'), jsonb_build_object('kind', 'day', 'day', r -> 'day', 'type', r -> 'kind'),
      (select i.city from public.inventory i where i.property_id = r ->> 'property_id'));
  else
    null;
  end case;
  exception when others then
    -- The log must never stop the work it records.
    raise notice 'crm_head_audit %: %', tg_table_name, sqlerrm;
  end;
  return null;
end;
$$;

do $$
declare
  t text;
begin
  foreach t in array array['inventory', 'crm_clients', 'crm_activities', 'crm_client_requirements', 'crm_shortlists',
                           'crm_priority_clients', 'broker_partners', 'partner_entitlements', 'steal_deals', 'day_deals'] loop
    if to_regclass('public.' || t) is null then continue; end if;
    execute format('drop trigger if exists zz_crm_head_audit on public.%I', t);
    execute format('create trigger zz_crm_head_audit after insert or update or delete on public.%I
                    for each row execute function public.crm_head_audit()', t);
  end loop;
end $$;

/* ── Inventory requests to partners ────────────────────────────────────────── */

create table if not exists public.partner_inventory_requests (
  id          uuid primary key default gen_random_uuid(),
  created_at  timestamptz not null default now(),
  created_by  text not null default '',
  city        text not null default 'Bengaluru',
  client_id   uuid references public.crm_clients (id) on delete set null,   -- never shown to partners
  areas       text[] not null default '{}',
  flat_types  text[] not null default '{}',
  budget_min  int,
  budget_max  int,
  move_in     date,
  furnishing  text not null default '',
  note        text not null default '',
  status      text not null default 'open' check (status in ('open', 'done')),
  expires_at  timestamptz not null default now() + interval '7 days',
  closed_at   timestamptz,
  closed_by   text not null default ''
);
create index if not exists partner_inventory_requests_city_idx on public.partner_inventory_requests (city, created_at desc);
create index if not exists partner_inventory_requests_client_idx on public.partner_inventory_requests (client_id);

create table if not exists public.partner_inventory_request_targets (
  request_id   uuid not null references public.partner_inventory_requests (id) on delete cascade,
  broker_id    uuid not null references auth.users (id) on delete cascade,
  sent_at      timestamptz not null default now(),
  whatsapp_at  timestamptz,
  seen_at      timestamptz,
  response     text check (response in ('none', 'added')),
  responded_at timestamptz,
  property_ids text[] not null default '{}',
  primary key (request_id, broker_id)
);
create index if not exists partner_inventory_request_targets_broker_idx on public.partner_inventory_request_targets (broker_id, sent_at desc);

alter table public.partner_inventory_requests enable row level security;
alter table public.partner_inventory_request_targets enable row level security;
revoke all on public.partner_inventory_requests from anon, authenticated;
revoke all on public.partner_inventory_request_targets from anon, authenticated;
-- Everything goes through the functions below.

/** The ask, in one line: "2 BHK / 3 BHK · HSR Layout, Koramangala · ₹30,000–₹40,000 · semi-furnished · by 5 Jan". */
create or replace function public.inventory_request_line(p_req uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select concat_ws(' · ',
           nullif(array_to_string(r.flat_types, ' / '), ''),
           nullif(array_to_string(r.areas, ', '), ''),
           case when r.budget_min is not null and r.budget_max is not null then '₹' || to_char(r.budget_min, 'FM99,99,999') || '–₹' || to_char(r.budget_max, 'FM99,99,999')
                when r.budget_max is not null then 'up to ₹' || to_char(r.budget_max, 'FM99,99,999')
                when r.budget_min is not null then 'from ₹' || to_char(r.budget_min, 'FM99,99,999') end,
           nullif(lower(r.furnishing), ''),
           case when r.move_in is not null then 'by ' || to_char(r.move_in, 'FMDD Mon') end)
    from public.partner_inventory_requests r where r.id = p_req;
$$;

/** Approved partners who work p_city, with their live flats there and in p_areas. For the CRM's picker. */
create or replace function public.crm_inventory_request_partners(p_city text, p_areas text[] default '{}')
returns table (user_id uuid, name text, phone text, agency text, flats int, in_areas int, last_request timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if not public.crm_city_ok(p_city) then raise exception 'You don''t work %.', p_city using errcode = '42501'; end if;
  return query
    select b.user_id, b.name, b.phone, b.agency,
           (select count(*)::int from public.partner_listings pl join public.inventory i on i.property_id = pl.property_id
             where pl.broker_id = b.user_id and i.city = p_city and i.status = 'published'),
           (select count(*)::int from public.partner_listings pl join public.inventory i on i.property_id = pl.property_id
             where pl.broker_id = b.user_id and i.city = p_city and i.status = 'published'
               and cardinality(coalesce(p_areas, '{}')) > 0
               and (lower(i.area) = any (select lower(a) from unnest(p_areas) a))),
           (select max(t.sent_at) from public.partner_inventory_request_targets t where t.broker_id = b.user_id)
      from public.broker_partners b
     where b.status = 'approved'
       and (b.city = p_city or p_city = any (coalesce(b.extra_cities, '{}')))
     order by 6 desc, 5 desc, b.name;
end;
$$;

/** Send a request to partners. → its id. */
create or replace function public.crm_inventory_request_create(
  p_city text, p_client uuid, p_areas text[], p_flat_types text[], p_budget_min int, p_budget_max int,
  p_move_in date, p_furnishing text, p_note text, p_partners uuid[])
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  rid  uuid;
  line text;
  b    uuid;
  n    int := 0;
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if coalesce(p_city, '') = '' or not exists (select 1 from public.cities c where c.name = p_city) then
    raise exception 'Pick a city.' using errcode = '22023';
  end if;
  if not public.crm_city_ok(p_city) then raise exception 'You don''t work %.', p_city using errcode = '42501'; end if;
  if cardinality(coalesce(p_partners, '{}')) = 0 then raise exception 'Pick at least one partner.' using errcode = '22023'; end if;
  if cardinality(coalesce(p_areas, '{}')) = 0 and cardinality(coalesce(p_flat_types, '{}')) = 0 and p_budget_max is null then
    raise exception 'Say what is needed: an area, a flat type or a budget.' using errcode = '22023';
  end if;
  if p_client is not null and not exists (select 1 from public.crm_clients c where c.id = p_client) then
    raise exception 'Client not found.' using errcode = 'P0002';
  end if;

  insert into public.partner_inventory_requests (created_by, city, client_id, areas, flat_types, budget_min, budget_max, move_in, furnishing, note)
  values (lower(coalesce(auth.jwt() ->> 'email', '')), p_city, p_client,
          array(select distinct trim(a) from unnest(coalesce(p_areas, '{}')) a where trim(a) <> ''),
          array(select distinct trim(a) from unnest(coalesce(p_flat_types, '{}')) a where trim(a) <> ''),
          nullif(p_budget_min, 0), nullif(p_budget_max, 0), p_move_in, coalesce(trim(p_furnishing), ''), left(coalesce(trim(p_note), ''), 500))
  returning id into rid;
  line := public.inventory_request_line(rid);

  for b in
    select bp.user_id from public.broker_partners bp
     where bp.user_id = any (p_partners) and bp.status = 'approved'
       and (bp.city = p_city or p_city = any (coalesce(bp.extra_cities, '{}')))
  loop
    insert into public.partner_inventory_request_targets (request_id, broker_id) values (rid, b) on conflict do nothing;
    insert into public.partner_notifications (broker_id, kind, title, body, link)
    values (b, 'inventory_request', 'MovEazy needs a flat — do you have one?', coalesce(line, ''), '/requests');
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'None of those partners work % (or they are not approved).', p_city using errcode = '22023'; end if;

  perform public.crm_head_log('request_sent', 'request', rid::text, coalesce(line, ''),
    jsonb_build_object('partners', n, 'client', p_client, 'client_name', public.crm_head_client_label(p_client)), p_city);
  return rid;
end;
$$;

/** The WhatsApp button was pressed for one partner. */
create or replace function public.crm_inventory_request_whatsapp(p_request uuid, p_partner uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  nm text;
  ct text;
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  update public.partner_inventory_request_targets set whatsapp_at = now() where request_id = p_request and broker_id = p_partner;
  select coalesce(nullif(b.name, ''), b.phone) into nm from public.broker_partners b where b.user_id = p_partner;
  select r.city into ct from public.partner_inventory_requests r where r.id = p_request;
  perform public.crm_head_log('request_whatsapp', 'request', p_request::text, coalesce(nm, 'a partner'),
    jsonb_build_object('partner', p_partner), coalesce(ct, ''));
end;
$$;

/** Close (or reopen for 7 more days). */
create or replace function public.crm_inventory_request_close(p_request uuid, p_reopen boolean default false)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  ct text;
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select r.city into ct from public.partner_inventory_requests r where r.id = p_request;
  if ct is null then raise exception 'Request not found.' using errcode = 'P0002'; end if;
  if not public.crm_city_ok(ct) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if coalesce(p_reopen, false) then
    update public.partner_inventory_requests set status = 'open', expires_at = now() + interval '7 days', closed_at = null, closed_by = ''
     where id = p_request;
  else
    update public.partner_inventory_requests set status = 'done', closed_at = now(), closed_by = lower(coalesce(auth.jwt() ->> 'email', ''))
     where id = p_request;
  end if;
  perform public.crm_head_log(case when p_reopen then 'request_reopened' else 'request_closed' end, 'request', p_request::text,
    coalesce(public.inventory_request_line(p_request), ''), '{}'::jsonb, ct);
end;
$$;

/** The CRM's list: every request in the cities you work (p_city: one, or null for all), newest first, with each partner's answer. */
create or replace function public.crm_inventory_requests(p_city text default null, p_limit int default 200)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(x order by x ->> 'created_at' desc) from (
      select jsonb_build_object(
               'id', r.id, 'created_at', r.created_at, 'created_by', r.created_by, 'city', r.city,
               'client_id', r.client_id, 'client_name', public.crm_head_client_label(r.client_id),
               'areas', r.areas, 'flat_types', r.flat_types, 'budget_min', r.budget_min, 'budget_max', r.budget_max,
               'move_in', r.move_in, 'furnishing', r.furnishing, 'note', r.note, 'line', public.inventory_request_line(r.id),
               'status', case when r.status = 'open' and r.expires_at < now() then 'expired' else r.status end,
               'expires_at', r.expires_at, 'closed_at', r.closed_at, 'closed_by', r.closed_by,
               'partners', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'user_id', t.broker_id, 'name', b.name, 'phone', b.phone, 'agency', b.agency,
                          'sent_at', t.sent_at, 'whatsapp_at', t.whatsapp_at, 'seen_at', t.seen_at,
                          'response', t.response, 'responded_at', t.responded_at,
                          'flats', coalesce((select jsonb_agg(jsonb_build_object('property_id', i.property_id, 'line', public.crm_head_flat_label(i.property_id),
                                                                                  'status', i.status))
                                               from public.inventory i where i.property_id = any (t.property_ids)), '[]'::jsonb))
                          order by t.responded_at desc nulls last, b.name)
                   from public.partner_inventory_request_targets t
                   left join public.broker_partners b on b.user_id = t.broker_id
                  where t.request_id = r.id), '[]'::jsonb)) x
        from public.partner_inventory_requests r
       where public.crm_city_ok(r.city) and (p_city is null or r.city = p_city)
       order by r.created_at desc
       limit greatest(1, least(coalesce(p_limit, 200), 1000))
    ) s), '[]'::jsonb);
end;
$$;

/** The partner's open requests: the need only, never the client. Marks them seen. */
create or replace function public.partner_inventory_requests()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  res jsonb;
begin
  if auth.uid() is null then raise exception 'Sign in first.' using errcode = '42501'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', r.id, 'created_at', r.created_at, 'city', r.city, 'areas', r.areas, 'flat_types', r.flat_types,
           'budget_min', r.budget_min, 'budget_max', r.budget_max, 'move_in', r.move_in, 'furnishing', r.furnishing,
           'note', r.note, 'line', public.inventory_request_line(r.id), 'expires_at', r.expires_at,
           'open', r.status = 'open' and r.expires_at >= now(),
           'response', t.response, 'responded_at', t.responded_at, 'added', cardinality(t.property_ids))
           order by (r.status = 'open' and r.expires_at >= now()) desc, r.created_at desc), '[]'::jsonb)
    into res
    from public.partner_inventory_request_targets t
    join public.partner_inventory_requests r on r.id = t.request_id
   where t.broker_id = auth.uid()
     and r.created_at > now() - interval '30 days';
  update public.partner_inventory_request_targets set seen_at = now() where broker_id = auth.uid() and seen_at is null;
  return res;
end;
$$;

/** The partner's answer: 'none' (don't have one). */
create or replace function public.partner_inventory_request_respond(p_request uuid, p_response text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  who text;
begin
  if p_response is distinct from 'none' then raise exception 'Unknown answer.' using errcode = '22023'; end if;
  update public.partner_inventory_request_targets
     set response = case when cardinality(property_ids) > 0 then 'added' else 'none' end, responded_at = now()
   where request_id = p_request and broker_id = auth.uid();
  if not found then raise exception 'Request not found.' using errcode = 'P0002'; end if;
  select * into r from public.partner_inventory_requests where id = p_request;
  select coalesce(nullif(b.name, ''), b.phone, 'A partner') into who from public.broker_partners b where b.user_id = auth.uid();
  if r.created_by <> '' then
    insert into public.crm_notifications (for_email, type, title, body, client_id)
    values (r.created_by, 'inventory_request', format('%s has no flat for your request', coalesce(who, 'A partner')),
            coalesce(public.inventory_request_line(p_request), ''), r.client_id);
  end if;
end;
$$;

/** A flat the partner just posted, for a request. Their own flats only. */
create or replace function public.partner_inventory_request_link(p_request uuid, p_property text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  who text;
begin
  if not exists (select 1 from public.partner_listings pl where pl.property_id = p_property and pl.broker_id = auth.uid()) then
    raise exception 'That is not your flat.' using errcode = '42501';
  end if;
  update public.partner_inventory_request_targets
     set response = 'added', responded_at = now(),
         property_ids = array(select distinct x from unnest(property_ids || array[p_property]) x)
   where request_id = p_request and broker_id = auth.uid();
  if not found then raise exception 'Request not found.' using errcode = 'P0002'; end if;
  select * into r from public.partner_inventory_requests where id = p_request;
  select coalesce(nullif(b.name, ''), b.phone, 'A partner') into who from public.broker_partners b where b.user_id = auth.uid();
  if r.created_by <> '' then
    insert into public.crm_notifications (for_email, type, title, body, client_id)
    values (r.created_by, 'inventory_request', format('%s added a flat for your request', coalesce(who, 'A partner')),
            concat_ws(' — ', public.crm_head_flat_label(p_property), p_property), r.client_id);
  end if;
end;
$$;

-- The partner hears about a request: widen the kinds the check allows.
do $$
declare
  d    text;
  vals text[];
begin
  select pg_get_constraintdef(oid) into d from pg_constraint where conname = 'partner_notifications_kind_check';
  if d is null then return; end if;
  vals := array(
    select w from (
      select (regexp_matches(d, '[a-z][a-z_]*', 'g'))[1] as w
      union select kind from public.partner_notifications
      union select 'inventory_request'
    ) x
    where w is not null and w not in ('kind', 'any', 'array', 'text', 'check')
    order by w);
  alter table public.partner_notifications drop constraint partner_notifications_kind_check;
  execute format('alter table public.partner_notifications add constraint partner_notifications_kind_check check (kind = any (%L::text[]))', vals);
end $$;

/* ── The super admin's tab and the 9:30 line ───────────────────────────────── */

/** The heads, for the tab's picker. Super admin only. */
create or replace function public.crm_inventory_heads()
returns table (email text, cities text[], notes text, created_at timestamptz, last_at timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_super_admin() then raise exception 'Not allowed.' using errcode = '42501'; end if;
  return query
    select lower(r.email), r.cities, r.notes, r.created_at,
           (select max(a.at) from public.crm_staff_activity a where lower(a.actor) = lower(r.email))
      from public.admin_roles r where r.role = 'city_inventory_head'
     union all
    select lower(a.actor), '{}'::text[], '(no longer a head)', null::timestamptz, max(a.at)
      from public.crm_staff_activity a
     where not exists (select 1 from public.admin_roles r where lower(r.email) = lower(a.actor) and r.role = 'city_inventory_head')
     group by lower(a.actor)
     order by 1;
end;
$$;

/** Yesterday, per head, in one line each. */
create or replace function public.crm_heads_yesterday_line()
returns text
language sql
stable
security definer
set search_path = public
as $$
  with day as (
    select ((now() at time zone 'Asia/Kolkata')::date - 1) d
  ), rows as (
    select lower(r.email) actor,
           count(a.*) filter (where a.kind = 'flat_added') added,
           count(a.*) filter (where a.kind = 'flat_edited') edited,
           count(a.*) filter (where a.kind = 'request_sent') requests,
           count(a.*) filter (where a.kind = 'flat_shared') shared,
           count(a.*) filter (where a.kind in ('client_action', 'client_updated', 'requirement_edited', 'priority_added', 'priority_removed')) actions
      from public.admin_roles r
      cross join day
      left join public.crm_staff_activity a
        on lower(a.actor) = lower(r.email)
       and a.at >= (day.d::timestamp at time zone 'Asia/Kolkata')
       and a.at < ((day.d + 1)::timestamp at time zone 'Asia/Kolkata')
     where r.role = 'city_inventory_head'
     group by 1
  )
  select string_agg(format('%s: %s added · %s edited · %s requests · %s shared · %s actions',
                           split_part(actor, '@', 1), added, edited, requests, shared, actions), E'\n' order by actor)
    from rows;
$$;

create or replace function public.crm_heads_digest()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  line text;
begin
  line := public.crm_heads_yesterday_line();
  if line is null then return null; end if;
  insert into public.crm_notifications (for_email, type, title, body)
  values ('yatharth200018@gmail.com', 'inventory_heads', 'City Inventory Heads — yesterday', line);
  return null;
exception when others then
  raise notice 'crm_heads_digest: %', sqlerrm;
  return null;
end;
$$;

drop trigger if exists zz_crm_heads_digest on public.follow_up_digests;
create trigger zz_crm_heads_digest after insert on public.follow_up_digests
  for each row execute function public.crm_heads_digest();

/* ── Who may call what ─────────────────────────────────────────────────────── */

do $$
declare
  f text;
begin
  foreach f in array array[
    'public.crm_is_inventory_head()', 'public.crm_team_emails()', 'public.crm_client_is_priority(uuid)',
    'public.crm_head_log(text, text, text, text, jsonb, text)', 'public.crm_head_flat_label(text)',
    'public.crm_head_client_label(uuid)', 'public.crm_head_diff(jsonb, jsonb, text[])', 'public.crm_head_audit()',
    'public.inventory_request_line(uuid)', 'public.crm_heads_yesterday_line()', 'public.crm_heads_digest()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array[
    'public.crm_log_view(text, text, text, text, jsonb)',
    'public.crm_inventory_request_partners(text, text[])',
    'public.crm_inventory_request_create(text, uuid, text[], text[], int, int, date, text, text, uuid[])',
    'public.crm_inventory_request_whatsapp(uuid, uuid)', 'public.crm_inventory_request_close(uuid, boolean)',
    'public.crm_inventory_requests(text, int)', 'public.partner_inventory_requests()',
    'public.partner_inventory_request_respond(uuid, text)', 'public.partner_inventory_request_link(uuid, text)',
    'public.crm_inventory_heads()'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- Policies call these as the signed-in user.
grant execute on function public.crm_is_inventory_head() to authenticated;
grant execute on function public.crm_client_is_priority(uuid) to authenticated;

commit;

-- == Verify ==================================================================
--   select proname from pg_proc where proname like 'crm_inventory_request%';
--   select tgname, tgrelid::regclass from pg_trigger where tgname = 'zz_crm_head_audit';
