-- ─────────────────────────────────────────────────────────────────────────────
-- Rental guide (moveazy.co.in/rental-guide, 2026-12-02).
--
-- A map-first renting guide, city by city (Bengaluru first): where to live
-- for one or more offices at peak hours, office-time jams and choke points,
-- today's and upcoming metro, and renting tips. The road network and the
-- default traffic numbers ship with the site (src/data/guide/<city>-*.json);
-- what the team can change lives here, per city:
--
--   rental_guide_settings   one row per city: settings jsonb
--       roads   { "<corridor key>": { "peak": km/h, "hours": [[8,11],[17,21]], "off": bool } }
--       chokes  [ { id, name, lat, lng, delay (min), hours, off } ]   (replaces the default list once saved)
--       metro   { "<line key>": { "opens": "2027-06", "status": "open"|"upcoming" } }
--       brokers int ("brokers mapped" on the How we work card)
--       tips    { "<tip key>": { "title": text, "body": text } }
--
--   rental_guide_get(city)          public: settings + the CRM standard rents (deal_standard_rents)
--   rental_guide_societies(city)    public: every listed-or-not, not hidden society as [name, lat, lng, page code|null]
--   crm_rental_guide_save(city, s)  CRM staff: replace the city's settings
--   rental_guide_send_flats(key, p) visitor ("Send me flats here"): their CRM lead becomes Active,
--                                   notes the plan and lands in Follow-ups
--
-- Re-runnable. Needs crm_schema.sql, lead_types.sql, deal_standards.sql, society_cities.sql, multi_city.sql.
-- ─────────────────────────────────────────────────────────────────────────────
begin;

create table if not exists public.rental_guide_settings (
  city       text primary key check (length(city) between 2 and 40),
  settings   jsonb not null default '{}'::jsonb check (jsonb_typeof(settings) = 'object' and pg_column_size(settings) < 200000),
  updated_at timestamptz not null default now(),
  updated_by text not null default ''
);
alter table public.rental_guide_settings enable row level security;
revoke all on public.rental_guide_settings from anon, authenticated;

/** The city's guide settings and its standard rents (areas only; the 'everywhere' row is not an area). */
create or replace function public.rental_guide_get(p_city text default 'Bengaluru')
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'city', public.normalize_city(coalesce(nullif(p_city, ''), 'Bengaluru')),
    'settings', coalesce((select g.settings from public.rental_guide_settings g
                           where g.city = public.normalize_city(coalesce(nullif(p_city, ''), 'Bengaluru'))), '{}'::jsonb),
    'rents', coalesce((select jsonb_agg(jsonb_build_object('area', d.area, 'label', d.label, 'r1', d.r1, 'r2', d.r2, 'r3', d.r3) order by d.area)
                         from public.deal_standard_rents d
                        where d.area <> '' and coalesce(d.r1, d.r2, d.r3) is not null), '[]'::jsonb)
  );
$$;

/**
 * Every society on the city's map: the ones with a page (researched or a
 * partner's) carry their code; the rest are name-only dots. Hidden ones
 * (not homes, duplicates) are left out.
 */
create or replace function public.rental_guide_societies(p_city text default 'Bengaluru')
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_array(s.name, round(s.lat::numeric, 5), round(s.lng::numeric, 5),
                                              case when public.sp_listed(s) then s.public_code end)
                            order by s.name), '[]'::jsonb)
    from public.society_prospects s
   where not s.hidden and s.lat is not null and s.lng is not null
     and s.city = public.normalize_city(coalesce(nullif(p_city, ''), 'Bengaluru'));
$$;

/** CRM → Rental guide: save a city's settings whole (validated for shape and size). */
create or replace function public.crm_rental_guide_save(p_city text, p_settings jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c   text := public.normalize_city(p_city);
  who text := coalesce(auth.jwt() ->> 'email', '');
  ch  jsonb;
begin
  if not public.is_crm_staff() then raise exception 'CRM staff only.' using errcode = '42501'; end if;
  if c is null or c = '' then raise exception 'Pick a city.' using errcode = '22023'; end if;
  if p_settings is null or jsonb_typeof(p_settings) <> 'object' then raise exception 'Settings must be an object.' using errcode = '22023'; end if;
  if p_settings ? 'roads' and jsonb_typeof(p_settings -> 'roads') <> 'object' then raise exception 'roads must be an object.' using errcode = '22023'; end if;
  if p_settings ? 'metro' and jsonb_typeof(p_settings -> 'metro') <> 'object' then raise exception 'metro must be an object.' using errcode = '22023'; end if;
  if p_settings ? 'tips' and jsonb_typeof(p_settings -> 'tips') <> 'object' then raise exception 'tips must be an object.' using errcode = '22023'; end if;
  if p_settings ? 'brokers' and (coalesce(jsonb_typeof(p_settings -> 'brokers'), '') <> 'number' or (p_settings ->> 'brokers')::numeric not between 0 and 10000000) then
    raise exception 'Brokers mapped must be a number.' using errcode = '22023';
  end if;
  if p_settings ? 'chokes' then
    if jsonb_typeof(p_settings -> 'chokes') <> 'array' or jsonb_array_length(p_settings -> 'chokes') > 300 then
      raise exception 'Choke points must be a list (up to 300).' using errcode = '22023';
    end if;
    for ch in select * from jsonb_array_elements(p_settings -> 'chokes') loop
      if coalesce(jsonb_typeof(ch -> 'lat'), '') <> 'number' or coalesce(jsonb_typeof(ch -> 'lng'), '') <> 'number'
         or (ch ->> 'lat')::numeric not between -90 and 90 or (ch ->> 'lng')::numeric not between -180 and 180 then
        raise exception 'Every choke point needs a map spot.' using errcode = '22023';
      end if;
      if coalesce(btrim(ch ->> 'name'), '') = '' then raise exception 'Every choke point needs a name.' using errcode = '22023'; end if;
      if coalesce(jsonb_typeof(ch -> 'delay'), '') <> 'number' or (ch ->> 'delay')::numeric not between 0 and 60 then
        raise exception 'A choke point''s extra wait is 0–60 minutes.' using errcode = '22023';
      end if;
    end loop;
  end if;
  if pg_column_size(p_settings) >= 200000 then raise exception 'Too much to save at once.' using errcode = '22023'; end if;
  insert into public.rental_guide_settings as g (city, settings, updated_at, updated_by)
  values (c, p_settings, now(), who)
  on conflict (city) do update set settings = excluded.settings, updated_at = now(), updated_by = who;
  return public.rental_guide_get(c);
end;
$$;

/**
 * "Send me flats here": the visitor's lead (found by their browser's lead key,
 * or their account) turns Active and the plan is noted for the team.
 * p: { summary: text (what the team reads), areas: [text], bhk: text, budget: int, city: text, people: [...] }.
 */
create or replace function public.rental_guide_send_flats(p_lead_key text, p jsonb)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  c       uuid;
  summary text := left(btrim(coalesce(p ->> 'summary', '')), 1500);
begin
  if p is null or jsonb_typeof(p) <> 'object' or pg_column_size(p) > 20000 then
    raise exception 'Nothing to send.' using errcode = '22023';
  end if;
  if coalesce(p_lead_key, '') ~ '^[0-9a-f]{32}$' then
    select crm_client_id into c from public.lead_intake where lead_key = p_lead_key;
  end if;
  if c is null and auth.uid() is not null then
    select id into c from public.crm_clients where user_id = auth.uid();
  end if;
  if c is null then return false; end if;
  perform public.crm_lead_activate(c, 'rental guide');
  update public.crm_clients set interests = interests || 'renting_guide'::text
   where id = c and not ('renting_guide' = any(interests));
  insert into public.crm_activities (client_id, type, body, meta)
  values (c, 'note', 'Rental guide — wants flats: ' || coalesce(nullif(summary, ''), '(no details)'),
          jsonb_build_object('source', 'rental_guide', 'plan', p - 'summary'));
  return true;
end;
$$;

revoke all on function public.rental_guide_get(text) from public;
grant execute on function public.rental_guide_get(text) to anon, authenticated;
revoke all on function public.rental_guide_societies(text) from public;
grant execute on function public.rental_guide_societies(text) to anon, authenticated;
revoke all on function public.crm_rental_guide_save(text, jsonb) from public, anon;
grant execute on function public.crm_rental_guide_save(text, jsonb) to authenticated;
revoke all on function public.rental_guide_send_flats(text, jsonb) from public;
grant execute on function public.rental_guide_send_flats(text, jsonb) to anon, authenticated;

commit;
