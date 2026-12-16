-- Brokers who come in as client leads: the CRM marks them Broker, and every
-- lead whose number is a broker shows as one.
--
-- Decided 2026-12-16:
--   * A lead is shown as Broker, automatically, when its number is a MovEazy
--     Partner's (any status; their second number counts too), is in the CRM
--     Brokers directory (crm_brokers), or was marked Broker by the team.
--     The lead stays where it is and is followed up like any other.
--   * Anyone who can edit clients may mark a lead Broker, picking the city.
--     - Already a partner on that number: nothing changes.
--     - Otherwise the number is added to the Brokers directory (once), and
--       - the lead has an account: it becomes an approved partner at once,
--       - it has none: the number is held, with no time limit, and becomes an
--         approved partner the moment it signs in to the Partners app.
--     Either way with NO Premium: Premium is only ever given from the CRM's
--     Premium control. The city picked is their home city.
--   * Undo drops the mark (and a held number). The partner record goes too only
--     when the mark made it and they have not used the Partners app since; the
--     directory entry goes only when the mark added it and no flat names it.
--   * Every mark and undo is in the lead's history, with who did it.
--
-- Run in the Supabase SQL editor AFTER crm_schema.sql, crm_property_internal.sql
-- (crm_brokers), partner_schema.sql, partner_contact_phone.sql (alt_phone),
-- multi_city.sql (city, normalize_city), app_analytics.sql and
-- crm_partners_not_leads.sql. Safe to re-run.

begin;

/* ── Marks ────────────────────────────────────────────────────────────────── */

create table if not exists public.crm_broker_marks (
  phone        text primary key check (phone ~ '^[6-9][0-9]{9}$'),
  client_id    uuid references public.crm_clients (id) on delete set null,
  city         text not null default 'Bengaluru',
  -- The partner account, once there is one.
  user_id      uuid references auth.users (id) on delete set null,
  joined_at    timestamptz,
  -- This mark created their broker_partners row (undo may remove it).
  made_partner boolean not null default false,
  -- The directory row this mark added (undo may remove it).
  directory_id uuid references public.crm_brokers (id) on delete set null,
  marked_by    text not null default '',
  created_at   timestamptz not null default now()
);
create index if not exists crm_broker_marks_client_idx on public.crm_broker_marks (client_id);
alter table public.crm_broker_marks enable row level security;
revoke all on table public.crm_broker_marks from public, anon, authenticated;

/* ── Internal ─────────────────────────────────────────────────────────────── */

/** The partner on this mobile (their own or second number), if any. */
create or replace function public.crm_partner_on_phone(p_phone text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select b.user_id
    from public.broker_partners b
   where p_phone <> ''
     and (public.normalize_mobile(coalesce(b.phone, '')) = p_phone
          or public.normalize_mobile(coalesce(b.alt_phone, '')) = p_phone)
   order by (b.status = 'approved') desc, b.created_at
   limit 1;
$$;

/** Has this partner used the Partners app since the given moment? */
create or replace function public.crm_partner_used_app(p_user uuid, p_since timestamptz)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.user_sessions s
                  where s.user_id = p_user and s.app = 'partner' and s.started_at >= p_since)
      or exists (select 1 from public.app_events e
                  where e.user_id = p_user and e.app = 'partner' and e.at >= p_since)
      or exists (select 1 from public.partner_listings l where l.broker_id = p_user)
      or exists (select 1 from public.broker_partners b
                  where b.user_id = p_user and b.profile_completed_at is not null);
$$;

/* ── A held number joins ──────────────────────────────────────────────────── */
-- partner_register (or the CRM, below) inserts the partner row: a number the
-- team marked joins approved, in the city the team picked. Nothing about
-- Premium is touched.
create or replace function public.broker_partners_from_mark()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare m public.crm_broker_marks;
begin
  select * into m from public.crm_broker_marks
   where phone = public.normalize_mobile(coalesce(new.phone, '')) and user_id is null;
  if found then
    if new.status = 'pending' then
      new.status := 'approved';
      new.approved_at := coalesce(new.approved_at, now());
      new.approved_by := left('crm mark · ' || coalesce(nullif(m.marked_by, ''), 'team'), 120);
    end if;
    new.city := m.city;
  end if;
  return new;
exception when others then
  -- Never stand between a broker and joining.
  raise warning 'broker_partners_from_mark(%): %', new.user_id, sqlerrm;
  return new;
end;
$$;

drop trigger if exists broker_partners_from_mark on public.broker_partners;
create trigger broker_partners_from_mark
  before insert on public.broker_partners
  for each row execute function public.broker_partners_from_mark();

create or replace function public.broker_partners_mark_joined()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.crm_broker_marks
     set user_id = new.user_id, joined_at = now()
   where phone = public.normalize_mobile(coalesce(new.phone, '')) and user_id is null;
  return new;
exception when others then
  raise warning 'broker_partners_mark_joined(%): %', new.user_id, sqlerrm;
  return new;
end;
$$;

drop trigger if exists broker_partners_mark_joined on public.broker_partners;
create trigger broker_partners_mark_joined
  after insert on public.broker_partners
  for each row execute function public.broker_partners_mark_joined();

/* ── For the CRM ──────────────────────────────────────────────────────────── */

/**
 * Every broker number the CRM knows: one row per 10-digit mobile, saying where
 * it is known from. The Leads list badges a lead whose number is here.
 */
create or replace function public.crm_broker_phones()
returns table (phone text, partner_status text, in_directory boolean, marked boolean, marked_city text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crm_staff() then
    raise exception 'Staff only.' using errcode = '42501';
  end if;
  return query
  with p as (
    select public.normalize_mobile(coalesce(b.phone, '')) as ph, b.status from public.broker_partners b
    union all
    select public.normalize_mobile(coalesce(b.alt_phone, '')), b.status from public.broker_partners b
  ), ps as (
    select p.ph, (array_agg(p.status order by (p.status = 'approved') desc, (p.status = 'pending') desc))[1] as status
      from p where p.ph <> '' group by p.ph
  ), d as (
    select distinct public.normalize_mobile(coalesce(c.phone, '')) as ph from public.crm_brokers c
  ), phones as (
    select ps.ph from ps
    union select d.ph from d where d.ph <> ''
    union select m.phone from public.crm_broker_marks m
  )
  select x.ph, ps.status,
         exists (select 1 from d where d.ph = x.ph),
         m.phone is not null, m.city
    from phones x
    left join ps on ps.ph = x.ph
    left join public.crm_broker_marks m on m.phone = x.ph;
end;
$$;

/** The team marks a lead Broker. */
create or replace function public.crm_mark_broker(p_client uuid, p_city text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  actor text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c     public.crm_clients;
  ph    text;
  cty   text := public.normalize_city(p_city);
  pid   uuid;
  acct  uuid;
  dir   uuid;
  made  boolean := false;
  em    text;
begin
  if not public.has_admin_scope('crm.clients.write') then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  select * into c from public.crm_clients where id = p_client;
  if not found then raise exception 'No such lead.' using errcode = 'P0002'; end if;
  ph := public.normalize_mobile(coalesce(c.phone, ''));
  if ph = '' then raise exception 'This lead has no mobile number.' using errcode = '22023'; end if;
  if cty = '' then raise exception 'Pick one of the cities.' using errcode = '22023'; end if;

  -- Already a partner on this number: nothing changes.
  pid := public.crm_partner_on_phone(ph);
  if pid is not null then
    return jsonb_build_object('state', 'partner', 'already', true);
  end if;
  -- Marked before (this lead or another with the same number).
  if exists (select 1 from public.crm_broker_marks m where m.phone = ph) then
    return jsonb_build_object('state', 'waiting', 'already', true);
  end if;

  -- The account behind the lead: its own, or the one that saved this number.
  acct := c.user_id;
  if acct is null then
    select u.id into acct
      from public.user_profiles u
     where public.normalize_mobile(coalesce(u.phone, '')) = ph
     order by u.id
     limit 1;
  end if;
  if acct is not null and not exists (select 1 from auth.users where id = acct) then
    acct := null;
  end if;
  -- That account is a partner under another number: nothing changes either.
  if acct is not null and exists (select 1 from public.broker_partners b where b.user_id = acct) then
    return jsonb_build_object('state', 'partner', 'already', true);
  end if;

  -- History first: a lead with a team entry is never tidied away when its
  -- partner row lands (crm_partners_not_leads.sql).
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (c.id, actor, 'note', 'Marked as broker · ' || cty,
          jsonb_build_object('kind', 'broker_mark', 'city', cty));

  -- The Brokers directory, once per number.
  if not exists (select 1 from public.crm_brokers b where public.normalize_mobile(coalesce(b.phone, '')) = ph) then
    insert into public.crm_brokers (name, phone, email, created_by)
    values (left(coalesce(nullif(btrim(c.name), ''), 'Broker'), 120), ph, lower(coalesce(c.email, '')), actor)
    returning id into dir;
  end if;

  insert into public.crm_broker_marks (phone, client_id, city, directory_id, marked_by)
  values (ph, c.id, cty, dir, actor);

  if acct is not null then
    select lower(coalesce(nullif(u.email, ''), c.email, '')) into em from auth.users u where u.id = acct;
    -- The before-insert trigger approves them and sets the city from the mark.
    insert into public.broker_partners (user_id, name, phone, email, status)
    values (acct, left(coalesce(nullif(btrim(c.name), ''), split_part(coalesce(em, ''), '@', 1)), 120),
            ph, coalesce(em, ''), 'pending')
    on conflict (user_id) do nothing;
    made := found;
    if made then
      update public.crm_broker_marks set made_partner = true where phone = ph;
    end if;
  end if;

  return jsonb_build_object('state', case when made then 'partner' else 'waiting' end,
                            'already', false, 'city', cty, 'directory', dir is not null);
end;
$$;

/** The team undoes a mark. */
create or replace function public.crm_unmark_broker(p_client uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  actor   text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c       public.crm_clients;
  m       public.crm_broker_marks;
  gone_p  boolean := false;
  gone_d  boolean := false;
begin
  if not public.has_admin_scope('crm.clients.write') then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  select * into c from public.crm_clients where id = p_client;
  if not found then raise exception 'No such lead.' using errcode = 'P0002'; end if;
  -- By the lead's number; or, if that has changed since, by the lead.
  select * into m from public.crm_broker_marks
   where phone = public.normalize_mobile(coalesce(c.phone, '')) or client_id = c.id
   order by (phone = public.normalize_mobile(coalesce(c.phone, ''))) desc
   limit 1
   for update;
  if not found then raise exception 'This lead is not marked as a broker.' using errcode = 'P0002'; end if;

  if m.made_partner and m.user_id is not null
     and not public.crm_partner_used_app(m.user_id, coalesce(m.joined_at, m.created_at)) then
    delete from public.broker_partners where user_id = m.user_id;
    gone_p := found;
  end if;
  if m.directory_id is not null
     and not exists (select 1 from public.inventory_private i where i.broker_id = m.directory_id) then
    delete from public.crm_brokers where id = m.directory_id;
    gone_d := found;
  end if;
  delete from public.crm_broker_marks where phone = m.phone;

  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (c.id, actor, 'note',
          'Broker mark undone' || case when m.user_id is not null and not gone_p then ' · stays a partner (used the Partners app)' else '' end,
          jsonb_build_object('kind', 'broker_unmark', 'partner_removed', gone_p, 'directory_removed', gone_d));

  return jsonb_build_object('partner_removed', gone_p, 'stays_partner', m.user_id is not null and not gone_p,
                            'directory_removed', gone_d);
end;
$$;

revoke all on function public.crm_partner_on_phone(text) from public, anon, authenticated;
revoke all on function public.crm_partner_used_app(uuid, timestamptz) from public, anon, authenticated;
revoke all on function public.broker_partners_from_mark() from public, anon, authenticated;
revoke all on function public.broker_partners_mark_joined() from public, anon, authenticated;
revoke all on function public.crm_broker_phones() from public, anon;
revoke all on function public.crm_mark_broker(uuid, text) from public, anon;
revoke all on function public.crm_unmark_broker(uuid) from public, anon;
grant execute on function public.crm_broker_phones() to authenticated;
grant execute on function public.crm_mark_broker(uuid, text) to authenticated;
grant execute on function public.crm_unmark_broker(uuid) to authenticated;

commit;
