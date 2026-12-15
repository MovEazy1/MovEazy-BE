-- partner_multi_city_societies.sql — a partner with extra cities (partner_multi_city.sql)
-- sees and onboards societies in every one of their cities.
-- society_cities.sql's three partner functions, with partner_cities() for partner_city().
--
-- Run after society_cities.sql and partner_multi_city.sql. Safe to re-run.

begin;

create or replace function public.partner_societies_nearby(p_lat numeric, p_lng numeric)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  me   uuid := public.sp_require();
  mine text[] := public.partner_cities(me);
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
         where not s.hidden and s.lat is not null and (s.city = any (mine) or s.onboard_by = me)
         order by 2 nulls last, s.name
         limit 120
      ) x), '[]'::jsonb);
end;
$$;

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
  if s.onboard_by is distinct from me and s.city <> all (public.partner_cities(me)) then
    raise exception 'This society is in %. You onboard societies in %.', s.city, array_to_string(public.partner_cities(me), ', ') using errcode = '42501';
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

create or replace function public.partner_society_add(p_name text, p_lat numeric, p_lng numeric, p_area text default '', p_road text default 'other')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me   uuid := public.sp_require();
  mine text;
  nm   text := regexp_replace(trim(coalesce(p_name, '')), '\s+', ' ', 'g');
  dup  record;
  pid  uuid;
begin
  if length(nm) < 3 then raise exception 'Give the society''s name.' using errcode = '22023'; end if;
  if p_lat is null or p_lng is null then
    raise exception 'Turn on location and stand at the society to add it.' using errcode = '22023';
  end if;
  -- The one of their cities the spot is in.
  select x into mine from unnest(public.partner_cities(me)) x where public.society_city_box_ok(x, p_lat, p_lng) limit 1;
  if mine is null then
    raise exception 'Stand at the society to add it — it must be in %.', array_to_string(public.partner_cities(me), ' or ') using errcode = '22023';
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

do $$
declare f text;
begin
  foreach f in array array['public.partner_societies_nearby(numeric, numeric)', 'public.partner_society_start(uuid)',
                           'public.partner_society_add(text, numeric, numeric, text, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

commit;
