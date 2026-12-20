-- ─────────────────────────────────────────────────────────────────────────────
-- CRM → Steal Deals, a section of its own (decided 2026-12-20).
--
-- 1. A picked flat that gets rented mid-week stays in the week, marked rented,
--    and no longer blocks adding or removing others ("isn't a live flat").
-- 2. Adding and removing touch only the flats named, so two people working on
--    the same week never undo each other (crm_deal_steal_add / _remove).
-- 3. A City Inventory Head sees and changes the deals of their cities only.
--
-- Run after find_deals_tracking.sql, multi_city.sql and city_inventory_head.sql.
-- Safe to re-run. Re-running any of those needs this one again.
-- ─────────────────────────────────────────────────────────────────────────────

begin;

/** A City Inventory Head works the deals of their own cities; everyone else as before. */
create or replace function public.crm_deal_city_guard(p_city text)
returns void
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if public.crm_is_inventory_head() and not public.crm_city_ok(p_city) then
    raise exception 'You don''t work %.', coalesce(p_city, 'that city') using errcode = '42501';
  end if;
end;
$$;

/** One city's week of Steal Deals and its Deal of the Day calendar from p_from to p_to. */
create or replace function public.crm_deals(p_week date, p_from date, p_to date, p_city text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  wk  date := date_trunc('week', coalesce(p_week, public.deal_this_monday()))::date;
  cty text := public.deal_city(p_city);
begin
  perform public.crm_deal_staff();
  perform public.crm_deal_city_guard(cty);
  return jsonb_build_object(
    'city', cty,
    'week_start', wk,
    'this_monday', public.deal_this_monday(),
    'today', (now() at time zone 'Asia/Kolkata')::date,
    'steal', coalesce((select jsonb_agg(public.crm_deal_flat(s.property_id) || jsonb_build_object('added_by', s.added_by) order by s.sort, s.created_at)
                         from public.steal_deals s join public.inventory i on i.property_id = s.property_id
                        where s.week_start = wk and i.city = cty), '[]'::jsonb),
    'weeks', coalesce((select jsonb_agg(jsonb_build_object('week_start', w.week_start, 'n', w.n) order by w.week_start desc)
                         from (select s.week_start, count(*) n from public.steal_deals s join public.inventory i on i.property_id = s.property_id
                                where i.city = cty group by s.week_start) w), '[]'::jsonb),
    'days', coalesce((select jsonb_agg(public.crm_deal_flat(d.property_id) || jsonb_build_object('day', d.day, 'slot', d.kind, 'set_by', d.set_by) order by d.day, d.kind)
                        from public.day_deals d
                       where d.city = cty and d.day between coalesce(p_from, current_date) and coalesce(p_to, current_date + 30)), '[]'::jsonb)
  );
end;
$$;

/** Set a city's Steal Deals for a week to exactly these flats, in this order (other cities' weeks untouched). */
create or replace function public.crm_deal_steal_set(p_week date, p_ids text[], p_city text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  who text := public.crm_deal_staff();
  wk  date := date_trunc('week', p_week)::date;
  -- Once each, in the order given.
  ids text[] := array(select x from unnest(coalesce(p_ids, '{}')) with ordinality u(x, n) where coalesce(x, '') <> '' group by x order by min(n));
  cty text := public.deal_city(coalesce(p_city, (select i.city from public.inventory i where i.property_id = (coalesce(p_ids, '{}'))[1])));
  bad text;
begin
  perform public.crm_deal_city_guard(cty);
  if p_week is null then raise exception 'Pick a week.' using errcode = '22023'; end if;
  -- A flat already in the week stays allowed once it is rented; only a new one must be live.
  select x into bad from unnest(ids) x
   where not exists (select 1 from public.inventory i where i.property_id = x and i.status = 'published')
     and not exists (select 1 from public.steal_deals s where s.week_start = wk and s.property_id = x) limit 1;
  if bad is not null then raise exception '% isn''t a live flat.', bad using errcode = '22023'; end if;
  select x into bad from unnest(ids) x
   where not exists (select 1 from public.inventory i where i.property_id = x and i.city = cty) limit 1;
  if bad is not null then raise exception '% is not a % flat.', bad, cty using errcode = '22023'; end if;

  delete from public.steal_deals s using public.inventory i
   where s.week_start = wk and i.property_id = s.property_id and i.city = cty and not (s.property_id = any(ids));
  insert into public.steal_deals (week_start, property_id, sort, added_by)
  select wk, x, n::int, who from unnest(ids) with ordinality u(x, n)
  on conflict (week_start, property_id) do update set sort = excluded.sort;
  return public.crm_deals(wk, null, null, cty);
end;
$$;

/** Add one live flat to its city's Steal Deals for a week; nothing else in the week changes. */
create or replace function public.crm_deal_steal_add(p_week date, p_property text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  who text := public.crm_deal_staff();
  wk  date := date_trunc('week', coalesce(p_week, public.deal_this_monday()))::date;
  cty text;
  st  text;
begin
  select i.city, i.status into cty, st from public.inventory i where i.property_id = p_property;
  if cty is null then raise exception '% isn''t a live flat.', coalesce(p_property, 'That') using errcode = '22023'; end if;
  perform public.crm_deal_city_guard(cty);
  if not exists (select 1 from public.steal_deals s where s.week_start = wk and s.property_id = p_property) then
    if st is distinct from 'published' then raise exception '% isn''t a live flat.', p_property using errcode = '22023'; end if;
    insert into public.steal_deals (week_start, property_id, sort, added_by)
    values (wk, p_property, (select coalesce(max(s.sort), 0) + 1 from public.steal_deals s where s.week_start = wk), who)
    on conflict (week_start, property_id) do nothing;
  end if;
  return public.crm_deals(wk, null, null, cty);
end;
$$;

/** Take flats out of a city's Steal Deals for a week; nothing else in the week changes. */
create or replace function public.crm_deal_steal_remove(p_week date, p_ids text[], p_city text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  wk  date := date_trunc('week', coalesce(p_week, public.deal_this_monday()))::date;
  cty text := public.deal_city(p_city);
begin
  perform public.crm_deal_staff();
  perform public.crm_deal_city_guard(cty);
  delete from public.steal_deals s using public.inventory i
   where s.week_start = wk and i.property_id = s.property_id and i.city = cty and s.property_id = any(coalesce(p_ids, '{}'));
  return public.crm_deals(wk, null, null, cty);
end;
$$;

/** Add every live flat of one type in one city to that city's Steal Deals, cheapest first. Any CRM user. */
create or replace function public.crm_deal_steal_add_kind(p_week date, p_kind text, p_city text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  wk  date := date_trunc('week', coalesce(p_week, public.deal_this_monday()))::date;
  cty text := public.deal_city(p_city);
  cur text[];
  more text[];
begin
  perform public.crm_deal_staff();
  perform public.crm_deal_city_guard(cty);
  if p_kind is null or p_kind not in ('1rk', '1bhk', '2bhk', '3bhk') then
    raise exception 'Pick a flat type.' using errcode = '22023';
  end if;
  select coalesce(array_agg(s.property_id order by s.sort, s.created_at), '{}') into cur
    from public.steal_deals s join public.inventory i on i.property_id = s.property_id
   where s.week_start = wk and i.city = cty;
  select coalesce(array_agg(i.property_id order by i.rent nulls last, i.property_id), '{}') into more
    from public.inventory i
   where i.status = 'published' and i.city = cty and public.deal_kind(i.flat_type) = p_kind and not (i.property_id = any(cur));
  return public.crm_deal_steal_set(wk, cur || more, cty);
end;
$$;

/** Set (or clear, with a null flat) a city's Deal of the Day for one type on one day. */
create or replace function public.crm_deal_day_set(p_day date, p_kind text, p_property text, p_city text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  who text := public.crm_deal_guard();
  k   text;
  cty text := public.deal_city(coalesce(p_city, (select i.city from public.inventory i where i.property_id = p_property)));
  fc  text;
begin
  perform public.crm_deal_city_guard(cty);
  if p_day is null or p_kind not in ('1rk', '1bhk', '2bhk', '3bhk') then
    raise exception 'Pick a day and a flat type.' using errcode = '22023';
  end if;
  if coalesce(p_property, '') = '' then
    delete from public.day_deals where day = p_day and kind = p_kind and city = cty;
    return public.crm_deals(null, p_day, p_day, cty);
  end if;
  select public.deal_kind(i.flat_type), i.city into k, fc from public.inventory i where i.property_id = p_property and i.status = 'published';
  if not found then raise exception '% isn''t a live flat.', p_property using errcode = '22023'; end if;
  if fc is distinct from cty then raise exception '% is not a % flat.', p_property, cty using errcode = '22023'; end if;
  if k is distinct from p_kind then
    raise exception 'That flat is not a % — pick one of that type.', case p_kind when '1rk' then '1 RK' when '1bhk' then '1 BHK' when '2bhk' then '2 BHK' else '3 BHK or bigger' end
      using errcode = '22023';
  end if;
  insert into public.day_deals (day, kind, city, property_id, set_by) values (p_day, p_kind, cty, p_property, who)
  on conflict (day, kind, city) do update set property_id = excluded.property_id, set_by = excluded.set_by, set_at = now();
  return public.crm_deals(null, p_day, p_day, cty);
end;
$$;

/** Deals' numbers (find_deals_tracking.sql); a City Inventory Head gets their cities' flats only. */
create or replace function public.crm_deal_stats(p_deal text, p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  len int := case when p_deal = 'steal' then 7 else 1 end;
begin
  perform public.crm_deal_staff();
  if p_deal not in ('steal', 'day') then raise exception 'Unknown deal.' using errcode = '22023'; end if;
  return jsonb_build_object(
    'periods', coalesce((
      select jsonb_agg(jsonb_build_object('key', x.deal_key, 'people', x.people, 'identified', x.identified) order by x.deal_key)
        from (
          select e.deal_key, count(distinct e.lead_key) people,
                 count(distinct coalesce(e.client_id, l.crm_client_id)) identified
            from public.deal_events e left join public.lead_intake l on l.lead_key = e.lead_key
           where e.deal = p_deal and e.deal_key between p_from and p_to
           group by e.deal_key
        ) x), '[]'::jsonb),
    'flats', coalesce((
      select jsonb_agg(jsonb_build_object('key', f.k, 'property_id', f.pid, 'opens', f.opens, 'likes', f.likes, 'visits', f.visits))
        from (
          select s.k, s.pid,
                 (select count(*) from public.deal_events e where e.deal = p_deal and e.deal_key = s.k and e.property_id = s.pid and e.kind = 'open') opens,
                 (select count(*) from (
                    select distinct on (e.lead_key) e.kind from public.deal_events e
                     where e.deal = p_deal and e.deal_key = s.k and e.property_id = s.pid and e.kind in ('like', 'unlike')
                     order by e.lead_key, e.at desc, e.id desc) z where z.kind = 'like') likes,
                 (select count(*) from public.visit_bookings v
                   where v.property_id = s.pid
                     and (v.created_at at time zone 'Asia/Kolkata')::date between s.k and s.k + (len - 1)) visits
            from (
              select distinct x.k, x.pid from (
                select s.week_start k, s.property_id pid from public.steal_deals s
                 where p_deal = 'steal' and s.week_start between p_from and p_to
                union
                select e.deal_key, e.property_id from public.deal_events e
                 where e.deal = p_deal and e.deal_key between p_from and p_to and e.property_id is not null
                union
                select d.day, d.property_id from public.day_deals d where p_deal = 'day' and d.day between p_from and p_to
              ) x
             where not public.crm_is_inventory_head()
                or exists (select 1 from public.inventory i where i.property_id = x.pid and public.crm_city_ok(i.city))
            ) s
        ) f), '[]'::jsonb));
end;
$$;

/** Who opened, liked or booked one deal flat (find_deals_tracking.sql); a head, their cities' flats only. */
create or replace function public.crm_deal_people(p_deal text, p_key date, p_property text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  len int := case when p_deal = 'steal' then 7 else 1 end;
begin
  perform public.crm_deal_staff();
  perform public.crm_deal_city_guard((select i.city from public.inventory i where i.property_id = p_property));
  return coalesce((
    with ev as (
      select coalesce(e.client_id, l.crm_client_id) cid, e.lead_key, e.kind, e.at, e.id
        from public.deal_events e left join public.lead_intake l on l.lead_key = e.lead_key
       where e.deal = p_deal and e.deal_key = p_key and e.property_id = p_property
    ),
    who as (
      select coalesce(ev.cid::text, ev.lead_key) who, max(ev.cid::text)::uuid cid,
             count(*) filter (where ev.kind = 'open') opens,
             (array_agg(ev.kind order by ev.at desc, ev.id desc) filter (where ev.kind in ('like', 'unlike')))[1] = 'like' liked,
             max(ev.at) filter (where ev.kind = 'like') liked_at,
             max(ev.at) last_at
        from ev group by 1
    ),
    vis as (
      select c.id cid, max(v.slot_at) visit_at, max(v.created_at) booked_at, max(v.status) visit_status
        from public.visit_bookings v join public.crm_clients c on c.user_id = v.user_id
       where v.property_id = p_property
         and (v.created_at at time zone 'Asia/Kolkata')::date between p_key and p_key + (len - 1)
       group by c.id
    ),
    allp as (
      select coalesce(w.cid, vis.cid) cid, coalesce(w.who, vis.cid::text) who, coalesce(w.opens, 0) opens, coalesce(w.liked, false) liked,
             w.liked_at, vis.visit_at, vis.visit_status, vis.booked_at, greatest(w.last_at, vis.booked_at) last_at
        from who w full join vis on vis.cid = w.cid
    )
    select jsonb_agg(jsonb_build_object(
             'client_id', a.cid, 'name', coalesce(c.name, ''), 'phone', coalesce(c.phone, ''), 'opens', a.opens,
             'liked', a.liked, 'liked_at', a.liked_at, 'visit_at', a.visit_at, 'visit_status', coalesce(a.visit_status, ''),
             'booked_at', a.booked_at, 'last_at', a.last_at)
           order by (a.cid is null), (a.booked_at is null), (not a.liked), a.last_at desc nulls last)
      from allp a left join public.crm_clients c on c.id = a.cid), '[]'::jsonb);
end;
$$;

revoke all on function public.crm_deal_city_guard(text) from public, anon, authenticated;
do $$
declare f text;
begin
  foreach f in array array['public.crm_deals(date, date, date, text)', 'public.crm_deal_steal_set(date, text[], text)',
                           'public.crm_deal_steal_add(date, text)', 'public.crm_deal_steal_remove(date, text[], text)',
                           'public.crm_deal_steal_add_kind(date, text, text)', 'public.crm_deal_day_set(date, text, text, text)',
                           'public.crm_deal_stats(text, date, date)', 'public.crm_deal_people(text, date, text)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

commit;
