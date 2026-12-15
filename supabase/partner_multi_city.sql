-- partner_multi_city.sql — a partner can work in more than one city.
--
-- Decided 2026-12-15. A partner signs up in one city (broker_partners.city,
-- multi_city.sql). The CRM (CRM → Partners, anyone with partners.manage) can
-- give some partners extra cities (broker_partners.extra_cities). The extra
-- cities unlock everything there, as if it were their own city:
--   * MovEazy leads of those cities (assignments, lead requests, matches);
--   * flats of those cities in the partner app, each at its own city's
--     property share (a Pune flat earns Pune's share);
--   * posting flats there (a flat's city follows its area: inventory_city_fill);
--   * the CRM can give them flats of those cities.
-- Societies: partner_multi_city_societies.sql.
-- Premium: a partner with extra cities pays the highest price of their cities
-- (partner_me's tiers and price_city). Unions stay in the creator's home city.
--
-- Every change of a partner's cities is kept in partner_city_log.
--
-- Run after multi_city.sql (and society_cities.sql). Safe to re-run.

begin;

alter table public.broker_partners add column if not exists extra_cities text[] not null default '{}';

create table if not exists public.partner_city_log (
  id           bigserial primary key,
  user_id      uuid not null,
  home_city    text not null default '',
  extra_cities text[] not null default '{}',
  changed_by   text not null default '',
  created_at   timestamptz not null default now()
);
create index if not exists partner_city_log_user_idx on public.partner_city_log (user_id, created_at desc);
alter table public.partner_city_log enable row level security;
drop policy if exists "crm reads partner city log" on public.partner_city_log;
create policy "crm reads partner city log" on public.partner_city_log for select to authenticated using (public.is_crm_staff());
grant select on public.partner_city_log to authenticated;

/** A partner's cities: their own (sign-up) city first, then the extra ones the CRM gave, A–Z. Bengaluru for anyone else. */
create or replace function public.partner_cities(p_user uuid default null)
returns text[]
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((
    select array[h.home] || array(
             select distinct x from (select public.normalize_city(e) as x from unnest(b.extra_cities) e) t
              where x <> '' and x <> h.home order by x)
      from public.broker_partners b
      cross join lateral (select coalesce(nullif(public.normalize_city(b.city), ''), 'Bengaluru') as home) h
     where b.user_id = coalesce(p_user, auth.uid())), array['Bengaluru']);
$$;

/** The CRM gives a partner extra cities (or takes them away: an empty list). Their own city stays. */
create or replace function public.crm_partner_set_extra_cities(p_user uuid, p_cities text[])
returns text[]
language plpgsql
security definer
set search_path = public
as $$
declare
  home  text;
  want  text[];
  bad   text;
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select coalesce(nullif(public.normalize_city(b.city), ''), 'Bengaluru') into home from public.broker_partners b where b.user_id = p_user;
  if home is null then raise exception 'No such partner.' using errcode = 'P0002'; end if;
  select e into bad from unnest(coalesce(p_cities, '{}')) e where trim(coalesce(e, '')) <> '' and public.normalize_city(e) = '' limit 1;
  if bad is not null then raise exception '"%" isn''t one of the cities.', bad using errcode = '22023'; end if;
  want := array(select distinct public.normalize_city(e) x from unnest(coalesce(p_cities, '{}')) e
                 where public.normalize_city(e) not in ('', home) order by 1);
  update public.broker_partners set extra_cities = want, updated_at = now() where user_id = p_user;
  insert into public.partner_city_log (user_id, home_city, extra_cities, changed_by)
  values (p_user, home, want, lower(coalesce(auth.jwt() ->> 'email', '')));
  return public.partner_cities(p_user);
end;
$$;

-- partner_me (multi_city.sql): plus every city of the partner, and the highest price of them.
create or replace function public.partner_me()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with c as (select * from public.city_program(public.partner_city())),
  -- A partner with extra cities pays the highest Premium price of their cities.
  pc as (select p.* from unnest(public.partner_cities()) with ordinality x(city, n)
           cross join lateral public.city_program(x.city) p
          order by p.premium_price desc, x.n limit 1)
  select jsonb_build_object(
    'partner', (select to_jsonb(p) from public.broker_partners p where p.user_id = auth.uid()),
    'staff', public.is_crm_staff(),
    'can_manage', public.has_admin_scope('partners.manage'),
    'city', (select c.city from c),
    'cities', to_jsonb(public.partner_cities()),
    'price_city', (select pc.city from pc),
    'property_share', (select c.property_share from c),
    'client_share', coalesce((select p.client_share_pct from public.broker_partners p where p.user_id = auth.uid()),
                             (select c.client_share from c)),
    'tiers', coalesce((
      select jsonb_object_agg(t.tier, jsonb_build_object(
        'label', t.label, 'is_free', t.is_free,
        'price_monthly', case when t.tier = 'moveazy_inventory' then (select pc.premium_price from pc) else t.price_monthly end,
        'trial_price', case when t.tier = 'moveazy_inventory' then (select pc.premium_price from pc) else t.trial_price end,
        'description', t.description,
        'active', public.partner_has_tier(t.tier),
        'ends_at', (select max(e.ends_at) from public.partner_entitlements e
                     where e.user_id = auth.uid() and e.tier = t.tier and now() < e.ends_at)))
        from public.partner_tiers t), '{}'::jsonb)
  );
$$;

-- partner_inventory (multi_city.sql): every city of the partner, each flat at its city's property share.
create or replace function public.partner_inventory()
returns table (
  property_id     text,
  source          text,       -- mine | moveazy | broker
  on_platform     boolean,    -- shared with all MovEazy brokers
  group_ids       uuid[],     -- groups it is shared with that the caller can see
  brokerage_pct   numeric,    -- what the CALLER earns on it (null: not offered)
  locked          boolean,
  status          text,
  title           text,
  city            text,
  area            text,
  nearby_areas    text[],
  full_address    text,
  landmark        text,
  latitude        numeric,
  longitude       numeric,
  rent            numeric,
  deposit         numeric,
  available_from  date,
  property_type   text,
  flat_type       text,
  bedrooms        int,
  bathrooms       int,
  furnishing      text,
  amenities       text[],
  description     text,
  images          text[],
  cover_image_url text,
  is_verified     boolean,
  lister_id       uuid,
  lister_name     text,
  lister_agency   text,
  lister_phone    text,
  created_at      timestamptz,
  updated_at      timestamptz,
  rent_flag       text,
  anonymous       boolean     -- another partner's (or MovEazy's) flat, not yet unlocked: no lister, no exact place
)
language sql
stable
security definer
set search_path = public
as $$
  with me as (
    select auth.uid() as uid,
           public.is_crm_staff() as staff,
           public.is_approved_partner() as partner,
           public.partner_has_tier('moveazy_inventory') as premium,
           public.partner_cities() as cities
  ),
  -- Each city's property share: a MovEazy flat earns its own city's.
  shares as (
    select x.name as city, (select c.property_share from public.city_program(x.name) c) as property_share from public.cities x
  ),
  my_groups as (
    select m.group_id from public.partner_group_members m, me where m.user_id = me.uid
  ),
  src as (
    select
      i.*,
      pl.broker_id as pl_broker,
      (pl.property_id is not null) as is_partner_listing,
      ps.share_pct as platform_pct,
      (
        select coalesce(array_agg(gs.group_id order by gs.group_id), '{}')
          from public.partner_group_shares gs, me
         where gs.property_id = i.property_id
           and (me.staff or gs.group_id in (select group_id from my_groups)
                or pl.broker_id = me.uid)
      ) as visible_groups,
      (
        select max(gs.share_pct)
          from public.partner_group_shares gs
         where gs.property_id = i.property_id
           and gs.group_id in (select group_id from my_groups)
      ) as best_group_pct,
      -- Anonymous — in the pool and in groups alike: not mine, no tenant of mine
      -- has liked it yet (partner_pool_unlocks), and not listed by a partner I
      -- brought in with my referral link.
      (not (select staff from me) and pl.broker_id is distinct from (select uid from me)
       and not exists (select 1 from public.partner_pool_unlocks u
                        where u.partner_id = (select uid from me) and u.property_id = i.property_id)
       and not exists (select 1 from public.broker_partners rb join public.broker_partners mb on mb.user_id = (select uid from me)
                        where rb.user_id = pl.broker_id and coalesce(mb.referral_code, '') <> '' and rb.referred_by = mb.referral_code)) as anon,
      -- The exact place: the lister, staff, or a broker the lister said yes to.
      (pl.broker_id = (select uid from me) or (select staff from me)
       or exists (select 1 from public.partner_location_requests lr
                   where lr.property_id = i.property_id and lr.requested_by = (select uid from me)
                     and lr.status = 'approved')) as place_open
    from public.inventory i
    left join public.partner_listings pl on pl.property_id = i.property_id
    left join public.partner_platform_shares ps on ps.property_id = i.property_id
  )
  select
    r.property_id,
    case when not r.is_partner_listing then 'moveazy'
         when r.pl_broker = me.uid then 'mine'
         else 'broker' end,
    r.platform_pct is not null,
    r.visible_groups,
    case when not r.is_partner_listing then coalesce(sh.property_share, (select c.property_share from public.city_program('Bengaluru') c))
         when r.pl_broker = me.uid then greatest(r.platform_pct, (select max(gs.share_pct) from public.partner_group_shares gs where gs.property_id = r.property_id))
         else greatest(r.platform_pct, r.best_group_pct) end,
    (not r.is_partner_listing and not me.premium),
    r.status,
    r.title, r.city, r.area, r.nearby_areas,
    -- MovEazy's own flats: on a plan. Another broker's: only once they have
    -- approved this caller's request -- until then, the area and nothing finer.
    case when r.anon or (not r.is_partner_listing and not me.premium) or (r.is_partner_listing and not r.place_open) then '' else r.full_address end,
    case when r.anon or (r.is_partner_listing and not r.place_open) then '' else r.landmark end,
    case when r.anon or (not r.is_partner_listing and not me.premium) or (r.is_partner_listing and not r.place_open) then null else r.latitude end,
    case when r.anon or (not r.is_partner_listing and not me.premium) or (r.is_partner_listing and not r.place_open) then null else r.longitude end,
    r.rent, r.deposit, r.available_from, r.property_type, r.flat_type, r.bedrooms, r.bathrooms,
    r.furnishing, r.amenities, r.description, r.images, r.cover_image_url, r.is_verified,
    case when r.is_partner_listing and not r.anon then r.pl_broker end,
    case when r.is_partner_listing and not r.anon then coalesce(nullif(bp.name, ''), r.poster_name) end,
    case when r.is_partner_listing and not r.anon then bp.agency end,
    case when r.is_partner_listing and not r.anon then coalesce(nullif(bp.phone, ''), r.phone) end,
    r.created_at, r.updated_at, r.rent_flag, r.anon
  from src r
  cross join me
  left join public.broker_partners bp on bp.user_id = r.pl_broker
  left join shares sh on sh.city = coalesce(r.city, 'Bengaluru')
  where (me.partner or me.staff)
    -- A broker sees their cities' flats (and always their own); staff see every city.
    and (me.staff or r.pl_broker = me.uid or coalesce(r.city, 'Bengaluru') = any (me.cities))
    and (
      -- MovEazy's own inventory, unless the CRM held it back.
      (not r.is_partner_listing and r.status = 'published' and (r.partner_visible or me.staff))
      -- Your own, in any state.
      or (r.is_partner_listing and r.pl_broker = me.uid)
      -- Someone else's, shared with everyone or with a group you are in now —
      -- for partners on a plan.
      or (r.is_partner_listing and r.status = 'published' and me.premium
          and (r.platform_pct is not null or r.best_group_pct is not null))
      -- Staff see every partner listing, group-only and paused ones included.
      or (r.is_partner_listing and me.staff)
    );
$$;

-- partner_assignment_city_guard (multi_city.sql): a lead of any of the partner's cities.
create or replace function public.partner_assignment_city_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  cc text;
  bc text[];
begin
  if coalesce(new.assigned_by, '') = 'website' then return new; end if;
  select c.city into cc from public.crm_clients c where c.id = new.client_id;
  if exists (select 1 from public.broker_partners b where b.user_id = new.broker_id) then
    bc := public.partner_cities(new.broker_id);
  end if;
  if cc is not null and bc is not null and cc <> all (bc) then
    raise exception 'This tenant is searching in %, and this partner works in %. Give them to a % partner.', cc, array_to_string(bc, ', '), cc
      using errcode = '22023';
  end if;
  return new;
end;
$$;

-- lead_candidates (multi_city.sql): tenants of any of the broker's cities.
create or replace function public.lead_candidates(p_request uuid)
returns table (client_id uuid, name text, phone text, localities text[], flat_types text[], budget_min numeric,
               budget_max numeric, move_in_raw text, move_in date, brokers int, fits int, active_at timestamptz)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  q public.partner_lead_requests;
  areas text[];
  types text[];
  bmin numeric;
  bmax numeric;
  bcities text[];
begin
  select * into q from public.partner_lead_requests where id = p_request;
  if q.id is null then raise exception 'No such request.' using errcode = '22023'; end if;
  bcities := public.partner_cities(q.broker_id);
  areas := array(select lower(jsonb_array_elements_text(coalesce(q.prefs -> 'areas', '[]'))));
  types := array(select lower(jsonb_array_elements_text(coalesce(q.prefs -> 'flat_types', '[]'))));
  bmin := nullif(q.prefs ->> 'budget_min', '')::numeric;
  bmax := nullif(q.prefs ->> 'budget_max', '')::numeric;
  return query
  select p.client_id, p.name, p.phone, p.localities, p.flat_types, p.budget_min, p.budget_max, p.move_in_raw, p.move_in,
         p.brokers,
         (case when cardinality(areas) = 0 or exists (select 1 from unnest(p.localities) l where lower(l) = any (areas)) then 1 else 0 end
        + case when cardinality(types) = 0 or exists (select 1 from unnest(p.flat_types) t where lower(t) = any (types)) then 1 else 0 end
        + case when (bmin is null and bmax is null) or coalesce(p.budget_max, p.budget_min) is null
                    or (coalesce(p.budget_max, p.budget_min) >= coalesce(bmin, 0) and coalesce(p.budget_max, p.budget_min) <= coalesce(bmax, 1e9))
               then 1 else 0 end)::int,
         p.active_at
    from public.moveazy_lead_pool() p
    join public.crm_clients cc on cc.id = p.client_id and cc.city = any (bcities)
   where p.brokers < 3
     and not exists (select 1 from public.partner_lead_assignments a where a.client_id = p.client_id and a.broker_id = q.broker_id)
   order by 11 desc, p.move_in nulls last, p.active_at desc
   limit 300;
end;
$$;

-- lead_candidates_for_flats (multi_city.sql): the same.
create or replace function public.lead_candidates_for_flats(p_broker uuid)
returns table (client_id uuid, fits int, property_id text)
language sql
stable
security definer
set search_path = public
as $$
  with flats as (
    select i.property_id, lower(coalesce(i.area, '')) as area,
           array(select lower(x) from unnest(coalesce(i.nearby_areas, '{}')) x) as nearby,
           lower(coalesce(i.flat_type, '')) as flat_type, i.rent
      from public.partner_listings pl join public.inventory i on i.property_id = pl.property_id
     where pl.broker_id = p_broker and i.status = 'published'
  ), scored as (
    select p.client_id, p.move_in, p.active_at, f.property_id,
           (case when exists (select 1 from unnest(p.localities) l where lower(l) = f.area or lower(l) = any (f.nearby)) then 2 else 0 end
          + case when cardinality(p.flat_types) = 0 or exists (select 1 from unnest(p.flat_types) t where lower(t) = f.flat_type) then 1 else 0 end
          + case when f.rent is null or coalesce(p.budget_max, p.budget_min) is null
                      or (f.rent <= coalesce(p.budget_max, p.budget_min * 1.3) * 1.1 and f.rent >= coalesce(p.budget_min, 0) * 0.7)
                 then 1 else 0 end)::int as fits
      from public.moveazy_lead_pool() p
      join public.crm_clients cc on cc.id = p.client_id and cc.city = any (public.partner_cities(p_broker))
      cross join flats f
     where p.brokers < 3
       and not exists (select 1 from public.partner_lead_assignments a where a.client_id = p.client_id and a.broker_id = p_broker)
  ), best as (
    select distinct on (s.client_id) s.client_id, s.fits, s.property_id, s.move_in, s.active_at
      from scored s order by s.client_id, s.fits desc
  )
  select b.client_id, b.fits, b.property_id from best b
   where b.fits >= 3
   order by b.fits desc, b.move_in nulls last, b.active_at desc
   limit 300;
$$;

-- crm_listing_set_partner (multi_city.sql): a flat of any of the partner's cities.
create or replace function public.crm_listing_set_partner(p_property text, p_partner uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  inv   public.inventory;
  pl    public.partner_listings;
  owner text;
  who   public.broker_partners;
  share numeric;
begin
  if not (public.has_admin_scope('crm.properties.write') or public.has_admin_scope('partners.manage')) then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  select * into inv from public.inventory where property_id = p_property for update;
  if inv.property_id is null then raise exception 'No listing %.', p_property using errcode = 'P0002'; end if;
  select * into pl from public.partner_listings where property_id = p_property for update;

  if pl.property_id is not null and pl.mapped_by = '' then
    select coalesce(nullif(name, ''), 'a partner') into owner from public.broker_partners where user_id = pl.broker_id;
    raise exception '% added this flat in the partner app — it stays theirs.', owner using errcode = '22023';
  end if;

  if p_partner is null then
    if pl.property_id is not null then
      delete from public.partner_listings where property_id = p_property;
      update public.inventory set broker_id = pl.prev_broker_id where property_id = p_property and broker_id is not distinct from pl.broker_id;
    end if;
    return jsonb_build_object('partner', null);
  end if;

  select * into who from public.broker_partners where user_id = p_partner and status = 'approved';
  if who.user_id is null then raise exception 'Pick an approved partner.' using errcode = '22023'; end if;
  if pl.broker_id = p_partner then return jsonb_build_object('partner', who.name); end if;
  if coalesce(inv.city, 'Bengaluru') <> all (public.partner_cities(p_partner)) then
    raise exception 'This flat is in %, and % works in %.', inv.city, coalesce(nullif(who.name, ''), 'that partner'),
      array_to_string(public.partner_cities(p_partner), ', ') using errcode = '22023';
  end if;

  if pl.property_id is null then
    insert into public.partner_listings (property_id, broker_id, mapped_by, prev_broker_id)
    values (p_property, p_partner, lower(coalesce(auth.jwt() ->> 'email', '')), inv.broker_id);
  else
    -- A new partner: the old one's group shares go with them.
    delete from public.partner_group_shares where property_id = p_property;
    update public.partner_listings
       set broker_id = p_partner, mapped_by = lower(coalesce(auth.jwt() ->> 'email', '')), updated_at = now()
     where property_id = p_property;
  end if;
  -- Still in every Premium partner's pool, at the program's property share.
  select c.property_share into share from public.city_program(inv.city) c;
  insert into public.partner_platform_shares (property_id, share_pct)
  values (p_property, coalesce(share, 50))
  on conflict (property_id) do nothing;
  update public.inventory set broker_id = p_partner where property_id = p_property;

  insert into public.partner_notifications (broker_id, kind, title, body, link)
  values (p_partner, 'listing_assigned', 'A flat was added to your listings',
          trim(both ' ·' from concat_ws(' · ',
            nullif(case when coalesce(inv.bedrooms, 0) > 0 then inv.bedrooms || ' BHK' end, ''),
            nullif(inv.area, ''),
            case when coalesce(inv.rent, 0) > 0 then '₹' || to_char(inv.rent, 'FM99,99,999') end))
            || '. MovEazy gave it to you — it''s in My Inventory.',
          '/property/' || p_property);
  return jsonb_build_object('partner', who.name);
end;
$$;

-- crm_partner_set_city (multi_city.sql): the new home city leaves the extra list; logged.
create or replace function public.crm_partner_set_city(p_user uuid, p_city text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare c text := public.normalize_city(p_city);
begin
  if not public.has_admin_scope('partners.manage') then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if c = '' then raise exception 'Pick one of the cities.' using errcode = '22023'; end if;
  update public.broker_partners set city = c, extra_cities = array_remove(extra_cities, c), updated_at = now() where user_id = p_user;
  if not found then raise exception 'No such partner.' using errcode = 'P0002'; end if;
  insert into public.partner_city_log (user_id, home_city, extra_cities, changed_by)
  select b.user_id, b.city, b.extra_cities, lower(coalesce(auth.jwt() ->> 'email', '')) from public.broker_partners b where b.user_id = p_user;
  return c;
end;
$$;

/* ── Bengaluru's areas: HSR Extension is back on the pickers (2026-12-15) ── */
-- Once only: an area the CRM touched after today (switched off again, say) is left as it is.
update public.areas set active = true, updated_at = now()
 where city = 'Bengaluru' and lower(name) = 'hsr extension' and not active and updated_at < '2026-12-16T00:00:00+05:30';

/* ── Who may call what ─────────────────────────────────────────────────────── */
do $$
declare f text;
begin
  foreach f in array array['public.partner_cities(uuid)', 'public.crm_partner_set_extra_cities(uuid, text[])',
                           'public.crm_partner_set_city(uuid, text)', 'public.partner_me()', 'public.partner_inventory()',
                           'public.crm_listing_set_partner(text, uuid)'] loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
  foreach f in array array['public.partner_assignment_city_guard()', 'public.lead_candidates(uuid)', 'public.lead_candidates_for_flats(uuid)'] loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
end $$;

commit;
