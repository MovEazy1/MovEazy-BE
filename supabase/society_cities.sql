-- ─────────────────────────────────────────────────────────────────────────────
-- Societies in Mumbai and Gurugram too (decided 2026-11-29).
--
-- Run in the Supabase SQL editor AFTER society_partners.sql and multi_city.sql
-- (cities, crm_city_ok, partner_city). Safe to re-run.
--
-- Until now every society was Bangalore's. Now each carries its city:
--   * the import sends it (MovEazy-FE lib/societyCities.js holds which parts
--     of Mumbai — BMC limits — and Gurugram — Sectors 42–68, 32, Cyber City,
--     Udyog Vihar, Golf Course Extension Road — and their areas and zones);
--   * the CRM's Society prospects and Society leads show the cities a team
--     member works (crm_city_ok), and follow the city picker;
--   * a partner sees, starts and adds societies in their own city only;
--   * tenants see the societies of the city they're searching in
--     (societies_live p_cities; "Include NCR" sends the NCR cities);
--   * a tenant who asks for flats in a society is searching in its city, so
--     their CRM record moves there, as when they pick an area there.
-- The areas the CRM didn't have yet (Colaba, Wadala, Sector 65…) are added to
-- CRM → Areas for their city — in the dropdown, not as quick chips.
--
--   society_prospects.city            text → cities(name), Bengaluru before
--   society_prospects_import          + row "city"
--   society_prospects_list            + city; only cities the person works
--   societies_live(lat, lng, cities)  + p_cities (null: every city)
--   society_live_card                 + city
--   partner_societies_nearby          the partner's city only
--   partner_society_start             not another city's society
--   partner_society_add               a spot in the partner's city; city set
--   crm_society_leads                 + city; only cities the person works
--   society_leads → crm_clients.city  trigger society_lead_city_sync
-- ─────────────────────────────────────────────────────────────────────────────

begin;

alter table public.society_prospects add column if not exists city text not null default 'Bengaluru';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'society_prospects_city_fkey') then
    alter table public.society_prospects add constraint society_prospects_city_fkey
      foreign key (city) references public.cities (name) on update cascade;
  end if;
end $$;
create index if not exists society_prospects_city_idx on public.society_prospects (city, road);

/** Roughly where each city with societies is (s, w, n, e): a partner adding one must be standing in theirs. */
create or replace function public.society_city_box_ok(p_city text, p_lat numeric, p_lng numeric)
returns boolean
language sql
immutable
as $$
  select case p_city
    when 'Bengaluru' then p_lat between 12.6 and 13.3 and p_lng between 77.3 and 77.95
    when 'Mumbai'    then p_lat between 18.88 and 19.32 and p_lng between 72.75 and 73.05
    when 'Gurugram'  then p_lat between 28.33 and 28.56 and p_lng between 76.85 and 77.2
    else false end;
$$;

/* ── New areas for the new cities' societies (CRM → Areas; dropdown, not chips) ── */

insert into public.areas (city, name, chip, sort)
select x.city, x.name, false, 600 + x.n * 10
  from (
    select 'Mumbai' city, name, n from unnest(array[
      'Colaba', 'Cuffe Parade', 'Nariman Point', 'Marine Lines', 'Girgaon', 'Malabar Hill', 'Breach Candy', 'Tardeo',
      'Byculla', 'Parel', 'Mahim', 'Matunga', 'Wadala', 'Sion', 'Santacruz East', 'Jogeshwari', 'Malad East',
      'Kandivali East', 'Borivali East', 'Dahisar', 'Bhandup', 'Govandi', 'Mankhurd',
      -- in the society areas and maybe not in the city's list yet
      'Dadar', 'Vile Parle', 'Kurla', 'Mulund', 'Ghatkopar', 'Vikhroli', 'Kanjurmarg', 'Chandivali']) with ordinality u(name, n)
    union all
    select 'Gurugram', name, n from unnest(array[
      'Cyber City', 'Udyog Vihar', 'Sector 32', 'Sector 42', 'Sector 43', 'Sector 44', 'Sector 45', 'Sector 46', 'Sector 47',
      'Sector 48', 'Sector 49', 'Sector 50', 'Sector 51', 'Sector 52', 'Sector 52A', 'Sector 53', 'Sector 54', 'Sector 55',
      'Sector 56', 'Sector 57', 'Sector 58', 'Sector 59', 'Sector 60', 'Sector 61', 'Sector 62', 'Sector 63', 'Sector 64',
      'Sector 65', 'Sector 66', 'Sector 67', 'Sector 68', 'Sector 69', 'Sector 70', 'Sector 70A', 'Sector 72']) with ordinality u(name, n)
  ) x
 where not exists (select 1 from public.areas a where a.city = x.city and lower(trim(a.name)) = lower(x.name));

/* ── Import (society_areas.sql's, plus the row's city) ────────────────────── */

create or replace function public.society_prospects_import(p_rows jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  r      jsonb;
  a      jsonb;
  pid    uuid;
  isnew  boolean;
  added  int := 0;
  upd    int := 0;
  who    text := public.society_prospect_actor();
  ph     text;
  cty    text;
begin
  if not public.is_super_admin() then raise exception 'Only the super admin can import societies.' using errcode = '42501'; end if;
  if jsonb_typeof(p_rows) <> 'array' or jsonb_array_length(p_rows) > 500 then
    raise exception 'Send up to 500 societies at a time.' using errcode = '22023';
  end if;

  for r in select * from jsonb_array_elements(p_rows) loop
    continue when coalesce(r ->> 'place_id', '') !~ '^[A-Za-z0-9_-]+$' or length(r ->> 'place_id') not between 10 and 300 or length(trim(coalesce(r ->> 'name', ''))) < 2;
    cty := coalesce((select c.name from public.cities c where c.name = public.normalize_city(r ->> 'city')), 'Bengaluru');
    select id into pid from public.society_prospects where place_id = r ->> 'place_id';
    isnew := pid is null;
    if isnew then
      insert into public.society_prospects (place_id, name, road, city, area, address, lat, lng, maps_url, created_by, updated_by)
      values (r ->> 'place_id', left(trim(r ->> 'name'), 120),
              case when r ->> 'road' ~ '^[a-z][a-z0-9_]{1,23}$' then r ->> 'road' else 'hsr' end, cty,
              left(coalesce(r ->> 'area', ''), 80), left(coalesce(r ->> 'address', ''), 400),
              nullif(r ->> 'lat', '')::numeric, nullif(r ->> 'lng', '')::numeric,
              case when coalesce(r ->> 'maps_url', '') ~ '^https://' then left(r ->> 'maps_url', 400) else '' end, who, who)
      returning id into pid;
      added := added + 1;
    else
      update public.society_prospects s set
        lat = coalesce(nullif(r ->> 'lat', '')::numeric, s.lat),
        lng = coalesce(nullif(r ->> 'lng', '')::numeric, s.lng),
        address = coalesce(nullif(left(coalesce(r ->> 'address', ''), 400), ''), s.address),
        maps_url = case when coalesce(r ->> 'maps_url', '') ~ '^https://' then left(r ->> 'maps_url', 400) else s.maps_url end,
        updated_at = now()
       where s.id = pid;
      upd := upd + 1;
    end if;

    ph := regexp_replace(coalesce(r ->> 'phone', ''), '[^0-9+ -]', '', 'g');
    if length(regexp_replace(ph, '[^0-9]', '', 'g')) between 8 and 13
       and not exists (select 1 from public.society_prospect_contacts c where c.prospect_id = pid and c.kind = 'office') then
      insert into public.society_prospect_contacts (prospect_id, kind, name, phone, note, source, created_by)
      values (pid, 'office', 'Society office', left(ph, 20), 'From Google Maps', 'google', who);
    end if;

    if not exists (select 1 from public.society_prospect_contacts c where c.prospect_id = pid and c.kind = 'broker' and c.source = 'google') then
      for a in select * from jsonb_array_elements(coalesce(r -> 'agents', '[]'::jsonb)) limit 5 loop
        ph := regexp_replace(coalesce(a ->> 'phone', ''), '[^0-9+ -]', '', 'g');
        continue when length(regexp_replace(ph, '[^0-9]', '', 'g')) not between 8 and 13;
        insert into public.society_prospect_contacts (prospect_id, kind, name, phone, note, source, created_by)
        values (pid, 'broker', left(trim(coalesce(a ->> 'name', '')), 80), left(ph, 20),
                left(coalesce(a ->> 'note', 'Nearby agency on Google Maps'), 300), 'google', who);
      end loop;
    end if;
  end loop;
  return jsonb_build_object('added', added, 'updated', upd);
end;
$$;

/* ── CRM ──────────────────────────────────────────────────────────────────── */

/** The CRM's prospect list (society_partners.sql's), with each one's city — only the cities this person works. */
create or replace function public.society_prospects_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crm_staff() then raise exception 'CRM staff only.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', s.id, 'place_id', s.place_id, 'name', s.name, 'road', s.road, 'city', s.city, 'area', s.area,
             'lat', s.lat, 'lng', s.lng, 'status', s.status, 'last_contacted', s.last_contacted,
             'verified', s.verified, 'researched', s.researched_at is not null, 'hidden', s.hidden,
             'amenities', cardinality(s.amenities), 'photos', cardinality(s.photos), 'building_id', s.building_id,
             'contacts', (select count(*) from public.society_prospect_contacts c where c.prospect_id = s.id),
             'onboard_status', s.onboard_status, 'onboard_by_name', case when s.onboard_by is not null then public.sp_partner_name(s.onboard_by) end,
             'live', s.live, 'public_code', s.public_code, 'added_by_partner', s.added_by_partner,
             'leads', (select count(*) from public.society_leads l where l.prospect_id = s.id),
             'updated_at', s.updated_at)
           order by s.city, s.road, s.name)
      from public.society_prospects s
     where public.crm_city_ok(s.city)), '[]'::jsonb);
end;
$$;

/** Society leads (society_partners.sql's), with the society's city — only the cities this person works. */
create or replace function public.crm_society_leads()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crm_staff() then raise exception 'CRM staff only.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', l.id, 'society', s.name, 'society_id', s.id, 'area', s.area, 'city', s.city, 'partner', public.sp_partner_name(l.partner_id),
             'partner_phone', (select bp.phone from public.broker_partners bp where bp.user_id = l.partner_id),
             'client_id', l.client_id, 'name', l.name, 'phone', l.phone, 'stage', l.stage, 'stage_at', l.stage_at,
             'created_at', l.created_at, 'last_note', l.last_note,
             'events', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'actor', e.actor, 'kind', e.kind, 'body', e.body) order by e.at)
                                   from public.society_lead_events e where e.lead_id = l.id), '[]'::jsonb))
           order by l.created_at desc)
      from public.society_leads l join public.society_prospects s on s.id = l.prospect_id
     where public.crm_city_ok(s.city)), '[]'::jsonb);
end;
$$;

/* ── Partner app ──────────────────────────────────────────────────────────── */

/** Societies near a spot (or all, when no spot), nearest first, with who has each — in the partner's city. */
create or replace function public.partner_societies_nearby(p_lat numeric, p_lng numeric)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me   uuid := public.sp_require();
  mine text := public.partner_city(me);
begin
  return coalesce((
    select jsonb_agg(x.j order by x.d nulls last, x.name)
      from (
        select s.name, case when p_lat is null or s.lat is null then null else public.sp_metres(p_lat, p_lng, s.lat, s.lng) end d,
               jsonb_build_object(
                 'id', s.id, 'name', s.name, 'area', s.area, 'road', s.road, 'city', s.city, 'lat', s.lat, 'lng', s.lng,
                 'metres', case when p_lat is null or s.lat is null then null else round(public.sp_metres(p_lat, p_lng, s.lat, s.lng)) end,
                 'state', case
                   when s.onboard_status = 'approved' then case when s.onboard_by = me then 'mine_live' else 'onboarded' end
                   when s.onboard_by = me then 'mine'
                   when s.onboard_status = 'submitted' then 'onboarded'
                   when s.onboard_by is not null and s.onboard_locked_until > now() then 'locked'
                   else 'open' end,
                 'status', case when s.onboard_by = me then s.onboard_status end,
                 'by', case when s.onboard_by is not null and s.onboard_by <> me
                             and (s.onboard_status in ('submitted', 'approved') or s.onboard_locked_until > now())
                            then public.sp_partner_name(s.onboard_by) end,
                 'locked_until', case when s.onboard_by <> me then s.onboard_locked_until end,
                 -- For the map's preview card: the first amenities and the rents (the partner's, else research).
                 'amenities', to_jsonb(coalesce(s.amenities[1:6], '{}'::text[])),
                 'amenity_count', coalesce(cardinality(s.amenities), 0),
                 'rents', case when coalesce(s.partner_rents, '{}'::jsonb) <> '{}'::jsonb then s.partner_rents else coalesce(s.rents, '{}'::jsonb) end,
                 'contact_counts', case when s.onboard_by = me then public.sp_contact_counts(s.id, me) end) j
          from public.society_prospects s
         where not s.hidden and s.lat is not null and (s.city = mine or s.onboard_by = me)
         order by 2 nulls last, s.name
         limit 120
      ) x), '[]'::jsonb);
end;
$$;

/** Start (or pick back up) onboarding a society: it's yours for 7 days. Only in your own city. */
create or replace function public.partner_society_start(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := public.sp_require();
  s  public.society_prospects;
begin
  select * into s from public.society_prospects where id = p_id and not hidden for update;
  if s.id is null then raise exception 'No such society.' using errcode = '22023'; end if;
  if s.onboard_by is distinct from me and s.city <> public.partner_city(me) then
    raise exception 'This society is in %. You onboard societies in %.', s.city, public.partner_city(me) using errcode = '42501';
  end if;
  if s.onboard_by is distinct from me then
    if s.onboard_status in ('submitted', 'approved') then
      raise exception '% has already onboarded this society.', public.sp_partner_name(s.onboard_by) using errcode = '22023';
    end if;
    if s.onboard_by is not null and s.onboard_locked_until > now() then
      raise exception '% is onboarding this society until %.', public.sp_partner_name(s.onboard_by),
        to_char(s.onboard_locked_until at time zone 'Asia/Kolkata', 'DD Mon') using errcode = '22023';
    end if;
    update public.society_prospects set onboard_by = me, onboard_status = 'draft', onboard_started_at = now(),
           onboard_locked_until = now() + interval '7 days', onboard_note = '', updated_at = now()
     where id = p_id;
  elsif s.onboard_status = 'draft' and coalesce(s.onboard_locked_until, now()) < now() + interval '1 day' then
    -- Their own draft: back on it, for another 7 days from now.
    update public.society_prospects set onboard_locked_until = now() + interval '7 days', updated_at = now() where id = p_id;
  end if;
  return public.sp_json(p_id);
end;
$$;

/** A society that isn't on the map: name, and the spot the partner is standing at — in their city. */
create or replace function public.partner_society_add(p_name text, p_lat numeric, p_lng numeric, p_area text default '', p_road text default 'other')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me   uuid := public.sp_require();
  mine text := public.partner_city(me);
  nm   text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
  dup  record;
  pid  uuid;
begin
  if length(nm) < 3 then raise exception 'Give the society''s name.' using errcode = '22023'; end if;
  if p_lat is null or p_lng is null then
    raise exception 'Turn on location and stand at the society to add it.' using errcode = '22023';
  end if;
  if not public.society_city_box_ok(mine, p_lat, p_lng) then
    raise exception 'Stand at the society to add it — it must be in %.', mine using errcode = '22023';
  end if;
  select s.id, s.name into dup from public.society_prospects s
   where not s.hidden and s.lat is not null and public.sp_metres(p_lat, p_lng, s.lat, s.lng) < 250
     and (lower(s.name) like '%' || lower(split_part(nm, ' ', 1)) || '%' or lower(nm) like '%' || lower(split_part(s.name, ' ', 1)) || '%')
   limit 1;
  if dup.id is not null then
    raise exception '% is already on the map right here — open it from the list.', dup.name using errcode = '23505';
  end if;
  insert into public.society_prospects (name, road, city, area, lat, lng, added_by_partner, created_by, updated_by)
  values (left(nm, 120), case when p_road ~ '^[a-z][a-z0-9_]{1,23}$' then p_road else 'other' end, mine,
          left(coalesce(p_area, ''), 80), p_lat, p_lng, true, 'partner:' || me, 'partner:' || me)
  returning id into pid;
  return public.partner_society_start(pid);
end;
$$;

/* ── Tenants ──────────────────────────────────────────────────────────────── */

/** A live society for a card (society_partners.sql's), with its city. Never the gate — the spot is rounded to ~100 m. */
create or replace function public.society_live_card(s public.society_prospects)
returns jsonb
language sql
stable
as $$
  select jsonb_build_object(
    'code', s.public_code, 'name', s.name, 'area', s.area, 'road', s.road, 'city', s.city,
    'lat', round(s.lat, 3), 'lng', round(s.lng, 3), 'cover', coalesce(s.photos[1], ''), 'photos', cardinality(s.photos),
    'amenities', to_jsonb(s.amenities[1:6]), 'amenity_count', cardinality(s.amenities),
    'amenity_tags', to_jsonb(s.amenities), 'verified', s.live,
    'rents', case when s.partner_rents <> '{}'::jsonb then s.partner_rents else s.rents end,
    'facts', jsonb_build_object('builder', s.facts ->> 'builder', 'towers', s.facts ->> 'towers', 'total_flats', s.facts ->> 'total_flats'));
$$;

/** Every listed society in `p_cities` (null: every city), nearest first when a spot is given. */
drop function if exists public.societies_live(numeric, numeric);
create or replace function public.societies_live(p_lat numeric default null, p_lng numeric default null, p_cities text[] default null)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(public.society_live_card(s) || jsonb_build_object('metres',
           case when p_lat is null or s.lat is null then null else round(public.sp_metres(p_lat, p_lng, s.lat, s.lng)) end)
         order by case when p_lat is null or s.lat is null then null else public.sp_metres(p_lat, p_lng, s.lat, s.lng) end nulls last, s.name), '[]'::jsonb)
    from public.society_prospects s
   where public.sp_listed(s) and s.public_code is not null
     and (p_cities is null or cardinality(p_cities) = 0
          or s.city = any (array(select public.normalize_city(x) from unnest(p_cities) x)));
$$;

/**
 * Asking for flats in a society is searching in its city: the tenant's CRM
 * record moves there (crm_client_city_log notes the switch), as when they
 * pick an area there.
 */
create or replace function public.society_lead_city_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  c text;
begin
  select s.city into c from public.society_prospects s where s.id = new.prospect_id;
  if c is not null and new.client_id is not null then
    update public.crm_clients set city = c where id = new.client_id and city is distinct from c;
  end if;
  return new;
exception when others then
  raise warning 'society_lead_city_sync(%): %', new.id, sqlerrm;
  return new;
end;
$$;
drop trigger if exists society_lead_city_sync on public.society_leads;
create trigger society_lead_city_sync after insert on public.society_leads
  for each row execute function public.society_lead_city_sync();

/* ── Grants ───────────────────────────────────────────────────────────────── */

do $$
declare
  f text;
begin
  foreach f in array array['public.society_city_box_ok(text, numeric, numeric)', 'public.society_live_card(public.society_prospects)',
                           'public.society_lead_city_sync()'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  foreach f in array array[
    'public.society_prospects_import(jsonb)', 'public.society_prospects_list()', 'public.crm_society_leads()',
    'public.partner_societies_nearby(numeric, numeric)', 'public.partner_society_start(uuid)',
    'public.partner_society_add(text, numeric, numeric, text, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  execute 'revoke all on function public.societies_live(numeric, numeric, text[]) from public';
  execute 'grant execute on function public.societies_live(numeric, numeric, text[]) to anon, authenticated';
end $$;

commit;
