-- Human-facing property code:  [COUNTRY-]CITY-[AREA-]SERIAL
--   e.g.  BLR-HSR-00142   (Bengaluru, HSR, flat #142)
--         BLR-00142       (Bengaluru, locality not a registered area)
--         AE-DXB-JLT-00007 (international: ISO-2 country prefix, non-India only)
--
-- The internal inventory.property_id key is NEVER touched — every foreign key,
-- QR poster and shared link keeps working. `code` is a SEPARATE display label
-- that is:
--   • assigned by the DATABASE (atomic per-city serial, race-safe),
--   • FROZEN for life (set on insert only; a later area change never re-codes),
--   • backfilled onto every existing flat,
--   • resolvable in URLs alongside the old property_id.
--
-- City codes are our own registry (familiar over IATA): BLR MUM DEL GGN NOI HYD PUN.
-- Serial is per city, so the AREA segment is purely for readability — uniqueness
-- never depends on it. Safe to re-run.

begin;

/* ── 1. Cities: a short code + a country ─────────────────────────────────── */

alter table public.cities add column if not exists code    text;
alter table public.cities add column if not exists country text not null default 'IN';

update public.cities c set code = v.code
  from (values
    ('Bengaluru', 'BLR'), ('Mumbai', 'MUM'), ('Delhi', 'DEL'), ('Gurugram', 'GGN'),
    ('Noida', 'NOI'), ('Hyderabad', 'HYD'), ('Pune', 'PUN')
  ) as v(name, code)
 where c.name = v.name and coalesce(c.code, '') = '';

-- A city code is unique within its country (so property codes are globally unique).
create unique index if not exists cities_country_code_key
  on public.cities (country, upper(code)) where coalesce(code, '') <> '';

/* ── 2. Areas: a code, unique within the city ────────────────────────────── */

alter table public.areas add column if not exists code text;
create unique index if not exists areas_city_code_key
  on public.areas (city, upper(code)) where coalesce(code, '') <> '';

-- Suggest a clean 1–4 letter code from an area name, unique within the city.
create or replace function public.area_code_suggest(p_city text, p_name text, p_exclude uuid default null)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  base text := upper(regexp_replace(coalesce(p_name, ''), '[^A-Za-z]', '', 'g'));
  cand text;
  n int := 0;
begin
  if base = '' then base := 'X'; end if;
  base := left(base, 3);
  cand := base;
  while exists (select 1 from public.areas a
                 where a.city = p_city and upper(a.code) = cand
                   and (p_exclude is null or a.id <> p_exclude)) loop
    n := n + 1;
    cand := left(base, 2) || n::text;              -- HS1, HS2, …
    if n > 8 then cand := left(base, 1) || lpad(n::text, 2, '0'); end if;  -- H09, H10, …
    exit when n > 98;
  end loop;
  return cand;
end;
$$;

-- Seed codes for the Bengaluru areas the app shipped with (only where unset).
update public.areas a set code = v.code
  from (values
    ('HSR', 'HSR'), ('HSR Extension', 'HSX'), ('Koramangala', 'KOR'), ('Indiranagar', 'IND'),
    ('Bellandur', 'BEL'), ('Kudlu Gate', 'KUD'), ('Kudlu Road', 'KDR'), ('Harlur Road', 'HAR'),
    ('Silver County Road', 'SCR'), ('Whitefield', 'WFD'), ('Hoodi', 'HOO'), ('Electronic City', 'ECY'),
    ('Sarjapur', 'SAR'), ('BTM', 'BTM'), ('JP Nagar', 'JPN'), ('Marathahalli', 'MAR'),
    ('ITI Layout', 'ITI'), ('Jayanagar', 'JAY'), ('Hebbal', 'HEB'), ('Mahadevpura', 'MHD'),
    ('Bannerghatta Rd', 'BAN'), ('Yelahanka', 'YEL'), ('Rajajinagar', 'RAJ')
  ) as v(name, code)
 where a.city = 'Bengaluru' and lower(trim(a.name)) = lower(v.name) and coalesce(a.code, '') = '';

-- Every remaining area without a code gets an auto-suggested one.
do $$
declare r record;
begin
  for r in select id, city, name from public.areas where coalesce(code, '') = '' order by city, sort, name loop
    update public.areas set code = public.area_code_suggest(r.city, r.name, r.id) where id = r.id;
  end loop;
end $$;

/* ── 3. The per-city serial counter (race-safe) ──────────────────────────── */

create table if not exists public.city_code_counters (
  city        text primary key references public.cities (name) on update cascade,
  next_serial bigint not null default 0
);
alter table public.city_code_counters enable row level security;
revoke all on public.city_code_counters from anon, authenticated;
-- No policies: only the security-definer functions below ever touch it.

-- Allocate and return the next serial for a city (atomic: 1, 2, 3, …).
create or replace function public.alloc_city_serial(p_city text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare v bigint;
begin
  insert into public.city_code_counters as c (city, next_serial) values (p_city, 1)
  on conflict (city) do update set next_serial = c.next_serial + 1
  returning next_serial into v;
  return v;
end;
$$;

/* ── 4. Compose a code from city + area + serial ─────────────────────────── */

create or replace function public.compose_property_code(p_city text, p_area text, p_serial bigint)
returns text
language sql
stable
security definer
set search_path = public
as $$
  with c as (
    select coalesce(nullif(upper(code), ''), upper(left(regexp_replace(name, '[^A-Za-z]', '', 'g'), 3))) as citycode,
           coalesce(nullif(country, ''), 'IN') as country
      from public.cities where name = p_city
  ),
  a as (
    select upper(code) as areacode
      from public.areas
     where city = p_city and lower(trim(name)) = lower(trim(coalesce(p_area, ''))) and coalesce(code, '') <> ''
     limit 1
  )
  select
    case when (select country from c) is distinct from 'IN' then (select country from c) || '-' else '' end
    || coalesce((select citycode from c),
                upper(left(regexp_replace(coalesce(p_city, ''), '[^A-Za-z]', '', 'g'), 3)))
    || '-'
    || coalesce((select areacode from a) || '-', '')
    || lpad(p_serial::text, 5, '0');
$$;

/* ── 5. inventory.code + auto-set on insert (frozen) ─────────────────────── */

alter table public.inventory add column if not exists code text;
create unique index if not exists inventory_code_key
  on public.inventory (upper(code)) where coalesce(code, '') <> '';

-- inventory's reads are per-column grants, not table-wide (the row carries the
-- poster's phone/email — see inventory_schema.sql). A new column is not covered
-- automatically, so anon/authenticated requests that select or filter `code`
-- would fail with insufficient_privilege (42501). Grant it like the other
-- public columns so the shareable code is readable and look-up-able.
grant select (code) on public.inventory to anon, authenticated;

create or replace function public.inventory_code_set()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_city   text;
  v_serial bigint;
begin
  if coalesce(new.code, '') = '' then
    -- inventory_city_fill fires first (name sorts earlier) and has already set
    -- new.city to a real cities.name (or 'Bengaluru'); trust it, don't re-normalize
    -- (normalize_city only knows India, so it would drop an international city).
    v_city := new.city;
    if not exists (select 1 from public.cities where name = v_city) then v_city := 'Bengaluru'; end if;
    v_serial := public.alloc_city_serial(v_city);
    new.code := public.compose_property_code(v_city, new.area, v_serial);
  end if;
  return new;
end;
$$;

-- INSERT only: the code is frozen; editing the area later never re-codes a flat.
drop trigger if exists inventory_code_set on public.inventory;
create trigger inventory_code_set before insert on public.inventory
  for each row execute function public.inventory_code_set();

/* ── 6. Backfill every existing flat, per city, in creation order ────────── */

-- A flat's city = its normalised Indian city, else an exact cities.name match
-- (international), else Bengaluru. (Matches what inventory_city_fill stores.)
with resolved as (
  select i.property_id, i.area, i.created_at, i.code,
         coalesce(nullif(public.normalize_city(i.city), ''),
                  (select c.name from public.cities c where c.name = i.city),
                  'Bengaluru') as cty
    from public.inventory i
),
seq as (
  select property_id, area, cty,
         row_number() over (partition by cty order by created_at, property_id) as serial
    from resolved
)
update public.inventory i
   set code = public.compose_property_code(seq.cty, seq.area, seq.serial)
  from seq
 where i.property_id = seq.property_id and coalesce(i.code, '') = '';

-- Move each city's counter past the highest serial in use.
insert into public.city_code_counters (city, next_serial)
select cty, max(serial)
  from (
    select coalesce(nullif(public.normalize_city(i.city), ''),
                    (select c.name from public.cities c where c.name = i.city),
                    'Bengaluru') as cty,
           row_number() over (
             partition by coalesce(nullif(public.normalize_city(i.city), ''),
                                   (select c.name from public.cities c where c.name = i.city),
                                   'Bengaluru')
             order by i.created_at, i.property_id
           ) as serial
      from public.inventory i
  ) t
 where cty in (select name from public.cities)
 group by cty
on conflict (city) do update
  set next_serial = greatest(public.city_code_counters.next_serial, excluded.next_serial);

/* ── 7. Resolve a URL ref (old property_id OR new code) to the real id ───── */

create or replace function public.property_id_for(p_ref text)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select property_id from public.inventory
   where property_id = trim(coalesce(p_ref, ''))
      or upper(code) = upper(trim(coalesce(p_ref, '')))
   order by (property_id = trim(coalesce(p_ref, ''))) desc
   limit 1;
$$;
grant execute on function public.property_id_for(text) to anon, authenticated;

-- Helper functions stay internal (triggers / area_save call them as definer).
revoke all on function public.area_code_suggest(text, text, uuid) from public, anon, authenticated;
revoke all on function public.alloc_city_serial(text) from public, anon, authenticated;
revoke all on function public.compose_property_code(text, text, bigint) from public, anon, authenticated;

/* ── 8. area_save gains an optional, validated `code` ────────────────────── */

create or replace function public.area_save(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  aid uuid := nullif(p ->> 'id', '')::uuid;
  nm  text := regexp_replace(trim(coalesce(p ->> 'name', '')), '\s+', ' ', 'g');
  par uuid := nullif(p ->> 'parent_id', '')::uuid;
  cty text;
  cd  text;
begin
  if not public.is_super_admin() then raise exception 'Only the super admin can change the areas.' using errcode = '42501'; end if;
  if aid is null then
    cty := coalesce(nullif(public.normalize_city(p ->> 'city'), ''), 'Bengaluru');
  else
    select a.city into cty from public.areas a where a.id = aid;
  end if;
  if (aid is null or p ? 'name') and length(nm) not between 2 and 60 then
    raise exception 'Give the area a name (2 to 60 letters).' using errcode = '22023';
  end if;
  if (aid is null or p ? 'name') and exists (select 1 from public.areas a where a.city = cty and lower(trim(a.name)) = lower(nm) and a.id is distinct from aid) then
    raise exception '% is already on the % list.', nm, cty using errcode = '23505';
  end if;
  if p ? 'parent_id' and par is not null then
    if par = aid then raise exception 'An area can''t be inside itself.' using errcode = '22023'; end if;
    if not exists (select 1 from public.areas a where a.id = par) then raise exception 'That wider area isn''t on the list.' using errcode = '22023'; end if;
    if exists (select 1 from public.areas a where a.id = par and a.city <> cty) then
      raise exception 'That wider area is in another city.' using errcode = '22023';
    end if;
    if exists (select 1 from public.areas a where a.id = par and a.parent_id is not null) then
      raise exception 'That area is itself inside another; pick the wider one.' using errcode = '22023';
    end if;
    if aid is not null and exists (select 1 from public.areas a where a.parent_id = aid) then
      raise exception 'Other areas sit inside this one, so it can''t go inside another.' using errcode = '22023';
    end if;
  end if;

  -- A supplied code is cleaned (A–Z/0–9, 1–4) and must be unique in the city.
  if p ? 'code' then
    cd := left(upper(regexp_replace(coalesce(p ->> 'code', ''), '[^A-Za-z0-9]', '', 'g')), 4);
    if cd <> '' and exists (select 1 from public.areas a where a.city = cty and upper(a.code) = cd and a.id is distinct from aid) then
      raise exception 'Code % is already used in %.', cd, cty using errcode = '23505';
    end if;
  end if;

  if aid is null then
    insert into public.areas (city, name, chip, parent_id, sort, active, code)
    values (cty, nm, coalesce((p ->> 'chip')::boolean, false), par,
            coalesce((select max(a.sort) from public.areas a where a.active and a.city = cty), 0) + 10,
            coalesce((p ->> 'active')::boolean, true),
            coalesce(nullif(cd, ''), public.area_code_suggest(cty, nm)))
    returning id into aid;
  else
    update public.areas a set
      name       = case when p ? 'name' then nm else a.name end,
      chip       = case when p ? 'chip' then coalesce((p ->> 'chip')::boolean, false) else a.chip end,
      parent_id  = case when p ? 'parent_id' then par else a.parent_id end,
      active     = case when p ? 'active' then coalesce((p ->> 'active')::boolean, true) else a.active end,
      code       = case when p ? 'code' and cd <> '' then cd else a.code end,
      sort       = case when p ? 'active' and (p ->> 'active')::boolean and not a.active
                        then coalesce((select max(b.sort) from public.areas b where b.active and b.city = a.city), 0) + 10 else a.sort end,
      updated_at = now()
    where a.id = aid;
    if not found then raise exception 'That area isn''t on the list.' using errcode = '22023'; end if;
  end if;
  return (select to_jsonb(a) from public.areas a where a.id = aid);
end;
$$;
revoke all on function public.area_save(jsonb) from public, anon;
grant execute on function public.area_save(jsonb) to authenticated;

commit;
