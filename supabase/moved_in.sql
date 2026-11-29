-- Moved in: what a client sees once the CRM marks them closed, and what the
-- team learns from it.
--
--   · client_feedback     one row per closed client: 1–5 for speed,
--                          coordination and understanding the requirement,
--                          1–5 for the partner broker who handled them (when
--                          one did), who they would recommend, and — for
--                          Closed outside — why not MovEazy. Submitted once and
--                          locked; the CRM can reopen it.
--   · referral_payouts     refer a friend: ₹1,000 cash to the client once the
--                          friend takes a flat through us (Closed by us), and
--                          ₹1,000 off the friend's brokerage. Created by a
--                          trigger, paid by hand, ticked Paid by the super admin.
--   · crm_clients          feedback_token (the WhatsApp link, works signed out),
--                          referral_code (the client's share link), referred_by,
--                          referral_discount, referral_upi.
--
-- Reads for the page: moved_in_page(token) — the token from the link, or null
-- for the signed-in tenant's own record. Safe to re-run.

begin;

alter table public.crm_clients add column if not exists feedback_token    text;
alter table public.crm_clients add column if not exists referral_code     text;
alter table public.crm_clients add column if not exists referred_by       uuid references public.crm_clients (id) on delete set null;
alter table public.crm_clients add column if not exists referred_at       timestamptz;
alter table public.crm_clients add column if not exists referral_discount numeric;
alter table public.crm_clients add column if not exists referral_upi      text not null default '';
create unique index if not exists crm_clients_feedback_token_key on public.crm_clients (feedback_token) where feedback_token is not null;
create unique index if not exists crm_clients_referral_code_key  on public.crm_clients (referral_code)  where referral_code is not null;
create index if not exists crm_clients_referred_by_idx on public.crm_clients (referred_by) where referred_by is not null;

-- ── Feedback ─────────────────────────────────────────────────────────────────

create table if not exists public.client_feedback (
  client_id      uuid primary key references public.crm_clients (id) on delete cascade,
  closed_status  text not null default '' ,
  city           text not null default '',
  speed          smallint not null check (speed between 1 and 5),
  coordination   smallint not null check (coordination between 1 and 5),
  understanding  smallint not null check (understanding between 1 and 5),
  partner_id     uuid references auth.users (id) on delete set null,
  partner_rating smallint check (partner_rating between 1 and 5),
  recommend      text not null check (recommend in ('moveazy', 'ground_brokers', 'housing', 'nobroker', 'none')),
  lost_reason    text not null default '',
  lost_other     text not null default '',
  comment        text not null default '',
  locked         boolean not null default true,
  submitted_at   timestamptz not null default now(),
  reopened_by    text not null default '',
  reopened_at    timestamptz
);
create index if not exists client_feedback_submitted_idx on public.client_feedback (submitted_at desc);
create index if not exists client_feedback_partner_idx on public.client_feedback (partner_id) where partner_id is not null;

alter table public.client_feedback enable row level security;
drop policy if exists "crm reads feedback" on public.client_feedback;
create policy "crm reads feedback" on public.client_feedback for select to authenticated
  using (public.is_crm_staff());
revoke all on public.client_feedback from anon;
grant select on public.client_feedback to authenticated;

-- ── Referral payouts ─────────────────────────────────────────────────────────

create table if not exists public.referral_payouts (
  id          uuid primary key default gen_random_uuid(),
  referrer_id uuid not null references public.crm_clients (id) on delete cascade,
  friend_id   uuid not null unique references public.crm_clients (id) on delete cascade,
  amount      numeric not null default 1000,
  status      text not null default 'pending' check (status in ('pending', 'paid')),
  upi         text not null default '',
  paid_by     text not null default '',
  paid_at     timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists referral_payouts_referrer_idx on public.referral_payouts (referrer_id);

alter table public.referral_payouts enable row level security;
drop policy if exists "crm reads referral payouts" on public.referral_payouts;
create policy "crm reads referral payouts" on public.referral_payouts for select to authenticated
  using (public.is_crm_staff());
revoke all on public.referral_payouts from anon;
grant select on public.referral_payouts to authenticated;

-- A friend who takes a flat through us earns their referrer ₹1,000 and gets
-- ₹1,000 off their own brokerage. Moving them back out of Closed by us drops a
-- payout that is still pending; a paid one stays (the money has gone).
create or replace function public.referral_on_close()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status = 'closed_by_us' and new.referred_by is not null and new.referred_by <> new.id then
    insert into public.referral_payouts (referrer_id, friend_id, upi)
    select new.referred_by, new.id, coalesce((select r.referral_upi from public.crm_clients r where r.id = new.referred_by), '')
    on conflict (friend_id) do update
       set referrer_id = excluded.referrer_id
     where public.referral_payouts.status = 'pending';
    if new.referral_discount is null then
      update public.crm_clients set referral_discount = 1000 where id = new.id;
    end if;
  elsif new.status <> 'closed_by_us' or new.referred_by is null then
    delete from public.referral_payouts where friend_id = new.id and status = 'pending';
  end if;
  return new;
end;
$$;

drop trigger if exists crm_clients_referral_on_close on public.crm_clients;
create trigger crm_clients_referral_on_close
  after insert or update of status, referred_by on public.crm_clients
  for each row execute function public.referral_on_close();

-- ── Helpers ──────────────────────────────────────────────────────────────────

create or replace function public.moved_in_first_name(p text)
returns text language sql immutable as $$
  select coalesce(nullif(split_part(btrim(coalesce(p, '')), ' ', 1), ''), 'A friend')
$$;

/** Ensures the client has a feedback token and a referral code; returns the row. */
create or replace function public.moved_in_ensure_codes(p_client uuid)
returns public.crm_clients
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.crm_clients;
  code text;
  tries int := 0;
begin
  select * into c from public.crm_clients where id = p_client;
  if c.id is null then return c; end if;
  if c.feedback_token is null then
    update public.crm_clients set feedback_token = md5(gen_random_uuid()::text || gen_random_uuid()::text)
     where id = c.id returning * into c;
  end if;
  while c.referral_code is null and tries < 8 loop
    tries := tries + 1;
    code := upper(substr(md5(gen_random_uuid()::text), 1, 6));
    begin
      update public.crm_clients set referral_code = code where id = c.id returning * into c;
    exception when unique_violation then
      null;
    end;
  end loop;
  return c;
end;
$$;
revoke all on function public.moved_in_ensure_codes(uuid) from public, anon, authenticated;

/** The token's client, or the signed-in user's own. Null when neither. */
create or replace function public.moved_in_client(p_token text)
returns public.crm_clients
language sql
stable
security definer
set search_path = public
as $$
  select c.* from public.crm_clients c
   where (nullif(btrim(coalesce(p_token, '')), '') is not null and c.feedback_token = btrim(p_token) and length(btrim(p_token)) >= 16)
      or (nullif(btrim(coalesce(p_token, '')), '') is null and auth.uid() is not null and c.user_id = auth.uid())
   limit 1
$$;
revoke all on function public.moved_in_client(text) from public, anon, authenticated;

/** The partner broker who handled the client: one who closed them, else the latest assigned. */
create or replace function public.moved_in_partner(p_client uuid)
returns table (partner_id uuid, partner_name text)
language sql
stable
security definer
set search_path = public
as $$
  select a.broker_id, coalesce(nullif(btrim(b.name), ''), 'Your partner broker')
    from public.partner_lead_assignments a
    left join public.broker_partners b on b.user_id = a.broker_id
   where a.client_id = p_client
   order by (a.status = 'closed') desc, a.updated_at desc
   limit 1
$$;
revoke all on function public.moved_in_partner(uuid) from public, anon, authenticated;

-- ── The customer page ────────────────────────────────────────────────────────

create or replace function public.moved_in_page(p_token text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c    public.crm_clients;
  h    public.inventory;
  bname text := '';
  oname text := '';
  ophone text := '';
  pid  uuid;
  pname text;
  fb   public.client_feedback;
  flat jsonb := null;
  ref  jsonb;
  req  public.crm_client_requirements;
begin
  c := public.moved_in_client(p_token);
  if c.id is null then return jsonb_build_object('ok', false, 'reason', 'not_found'); end if;
  if c.status not in ('closed_by_us', 'closed_outside') then
    return jsonb_build_object('ok', false, 'reason', 'not_closed');
  end if;
  c := public.moved_in_ensure_codes(c.id);
  select * into req from public.crm_client_requirements where client_id = c.id;

  if c.status = 'closed_by_us' and nullif(c.closed_property_id, '') is not null then
    select * into h from public.inventory where property_id = upper(btrim(c.closed_property_id));
    if h.property_id is not null then
      select coalesce(ob.name, '') into bname from public.owner_buildings ob where ob.id = h.building_id;
      select coalesce(nullif(ip.poc_name, ''), ''),
             coalesce(nullif(ip.owner_phone, ''), nullif(ip.poc_phone, ''), '')
        into oname, ophone
        from public.inventory_private ip where ip.property_id = h.property_id;
      flat := jsonb_build_object(
        'property_id', h.property_id,
        'title', coalesce(h.title, ''),
        'building', coalesce(bname, ''),
        'flat_type', coalesce(h.flat_type, ''),
        'furnishing', coalesce(h.furnishing, ''),
        'area', coalesce(h.area, ''),
        'city', coalesce(h.city, ''),
        'address', coalesce(h.full_address, ''),
        'rent', coalesce(c.closed_rent, h.rent),
        'deposit', h.deposit,
        'owner_name', coalesce(oname, ''),
        'owner_phone', coalesce(ophone, '')
      );
    end if;
  end if;
  -- No flat ID on the close (the team typed "2 BHK", say): still show what we know.
  if flat is null and c.status = 'closed_by_us' and (nullif(btrim(coalesce(c.closed_property_id, '')), '') is not null or c.closed_rent is not null) then
    flat := jsonb_build_object(
      'property_id', '', 'title', '', 'building', '', 'furnishing', '', 'area', coalesce(req.localities[1], ''),
      'flat_type', coalesce(btrim(c.closed_property_id), ''), 'city', coalesce(c.city, ''), 'address', '',
      'rent', c.closed_rent, 'deposit', null, 'owner_name', '', 'owner_phone', '');
  end if;

  select p.partner_id, p.partner_name into pid, pname from public.moved_in_partner(c.id) p;
  select * into fb from public.client_feedback where client_id = c.id;

  select jsonb_build_object(
           'code', c.referral_code,
           'upi', coalesce(c.referral_upi, ''),
           'joined', count(f.id),
           'moved_in', count(f.id) filter (where f.status = 'closed_by_us'),
           'earned', coalesce(sum(rp.amount), 0),
           'paid', coalesce(sum(rp.amount) filter (where rp.status = 'paid'), 0),
           'pending', coalesce(sum(rp.amount) filter (where rp.status = 'pending'), 0),
           'needs_upi', bool_or(rp.status = 'pending') is true and coalesce(c.referral_upi, '') = '',
           'friends', coalesce(jsonb_agg(jsonb_build_object(
               'first_name', public.moved_in_first_name(f.name),
               'moved_in', f.status = 'closed_by_us',
               'paid', rp.status = 'paid') order by f.created_at desc) filter (where f.id is not null), '[]'::jsonb))
    into ref
    from (select 1) one
    left join public.crm_clients f on f.referred_by = c.id
    left join public.referral_payouts rp on rp.friend_id = f.id and rp.referrer_id = c.id;

  return jsonb_build_object(
    'ok', true,
    'status', c.status,
    'first_name', public.moved_in_first_name(c.name),
    'city', coalesce(c.city, 'Bengaluru'),
    'closed_at', c.closed_at,
    'flat', flat,
    'partner', case when pid is null then null else jsonb_build_object('id', pid, 'name', pname) end,
    'feedback', case when fb.client_id is null then null else jsonb_build_object(
        'speed', fb.speed, 'coordination', fb.coordination, 'understanding', fb.understanding,
        'partner_rating', fb.partner_rating, 'recommend', fb.recommend, 'lost_reason', fb.lost_reason,
        'lost_other', fb.lost_other, 'comment', fb.comment, 'submitted_at', fb.submitted_at) end,
    'can_submit', fb.client_id is null or not fb.locked,
    'referral', ref,
    'rent_prefill', jsonb_build_object(
        'city', coalesce(flat ->> 'city', c.city, ''),
        'area', coalesce(flat ->> 'area', req.localities[1], ''),
        'address', coalesce(flat ->> 'address', ''),
        'flat_type', coalesce(flat ->> 'flat_type', ''),
        'furnishing', coalesce(flat ->> 'furnishing', ''),
        'rent', coalesce(flat -> 'rent', to_jsonb(c.closed_rent)),
        'deposit', flat -> 'deposit',
        'owner_name', coalesce(flat ->> 'owner_name', ''),
        'owner_phone', coalesce(flat ->> 'owner_phone', ''),
        'tenant_name', coalesce(c.name, ''),
        'tenant_phone', coalesce(c.phone, ''),
        'tenant_email', coalesce(c.email, ''))
  );
end;
$$;
revoke all on function public.moved_in_page(text) from public;
grant execute on function public.moved_in_page(text) to anon, authenticated;

create or replace function public.moved_in_feedback(p_token text, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c   public.crm_clients;
  fb  public.client_feedback;
  pid uuid;
  sp int; co int; un int; pr int;
  rec text; lost text := ''; lost_o text := ''; note text;
  rec_label text;
begin
  c := public.moved_in_client(p_token);
  if c.id is null or c.status not in ('closed_by_us', 'closed_outside') then
    raise exception 'This feedback link is not active' using errcode = '22023';
  end if;
  select * into fb from public.client_feedback where client_id = c.id;
  if fb.client_id is not null and fb.locked then
    raise exception 'Feedback already submitted' using errcode = '22023';
  end if;

  sp := nullif(p ->> 'speed', '')::int;
  co := nullif(p ->> 'coordination', '')::int;
  un := nullif(p ->> 'understanding', '')::int;
  if coalesce(sp, 0) not between 1 and 5 or coalesce(co, 0) not between 1 and 5 or coalesce(un, 0) not between 1 and 5 then
    raise exception 'Please rate all three, 1 to 5' using errcode = '22023';
  end if;
  rec := coalesce(p ->> 'recommend', '');
  if rec not in ('moveazy', 'ground_brokers', 'housing', 'nobroker', 'none') then
    raise exception 'Please pick who you would recommend' using errcode = '22023';
  end if;

  select mp.partner_id into pid from public.moved_in_partner(c.id) mp;
  pr := case when pid is null then null else nullif(p ->> 'partner_rating', '')::int end;
  if pr is not null and pr not between 1 and 5 then pr := null; end if;

  if c.status = 'closed_outside' then
    lost := left(btrim(coalesce(p ->> 'lost_reason', '')), 60);
    if lost not in ('nobroker', 'housing', 'price', 'not_found', 'too_slow', 'direct', 'other') then lost := ''; end if;
    lost_o := case when lost = 'other' then left(btrim(coalesce(p ->> 'lost_other', '')), 300) else '' end;
  end if;
  note := left(btrim(coalesce(p ->> 'comment', '')), 1000);

  insert into public.client_feedback as f (client_id, closed_status, city, speed, coordination, understanding,
      partner_id, partner_rating, recommend, lost_reason, lost_other, comment, locked, submitted_at)
  values (c.id, c.status, coalesce(c.city, ''), sp, co, un, pid, pr, rec, lost, lost_o, note, true, now())
  on conflict (client_id) do update
     set closed_status = excluded.closed_status, city = excluded.city, speed = excluded.speed,
         coordination = excluded.coordination, understanding = excluded.understanding,
         partner_id = excluded.partner_id, partner_rating = excluded.partner_rating,
         recommend = excluded.recommend, lost_reason = excluded.lost_reason, lost_other = excluded.lost_other,
         comment = excluded.comment, locked = true, submitted_at = now();

  rec_label := case rec when 'moveazy' then 'MovEazy' when 'ground_brokers' then 'ground brokers'
                        when 'housing' then 'Housing' when 'nobroker' then 'NoBroker' else 'no platform' end;
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (c.id, '', 'system',
          format('Feedback · speed %s · coordination %s · understanding %s%s · would recommend %s%s',
                 sp, co, un, case when pr is null then '' else ' · partner ' || pr end, rec_label,
                 case when note = '' then '' else ' · “' || left(note, 140) || '”' end),
          jsonb_build_object('source', 'moved_in_feedback'));
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.moved_in_feedback(text, jsonb) from public;
grant execute on function public.moved_in_feedback(text, jsonb) to anon, authenticated;

/** UPI to receive referral money. Asked on the page only once a referral has closed. */
create or replace function public.moved_in_set_upi(p_token text, p_upi text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.crm_clients;
  v text := lower(btrim(coalesce(p_upi, '')));
begin
  c := public.moved_in_client(p_token);
  if c.id is null then raise exception 'This link is not active' using errcode = '22023'; end if;
  if v !~ '^[a-z0-9._-]{2,64}@[a-z0-9.-]{2,64}$' then
    raise exception 'That does not look like a UPI ID (name@bank)' using errcode = '22023';
  end if;
  update public.crm_clients set referral_upi = v where id = c.id;
  update public.referral_payouts set upi = v where referrer_id = c.id and status = 'pending';
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (c.id, '', 'system', 'Added a UPI ID for referral money', jsonb_build_object('source', 'referral_upi'));
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.moved_in_set_upi(text, text) from public;
grant execute on function public.moved_in_set_upi(text, text) to anon, authenticated;

-- ── The friend's side ────────────────────────────────────────────────────────

/** Who invited you — first name only — for the /r/<code> landing. */
create or replace function public.referral_open(p_code text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select jsonb_build_object('ok', true, 'first_name', public.moved_in_first_name(c.name), 'city', coalesce(c.city, ''))
       from public.crm_clients c where c.referral_code = upper(btrim(coalesce(p_code, ''))) limit 1),
    jsonb_build_object('ok', false))
$$;
revoke all on function public.referral_open(text) from public;
grant execute on function public.referral_open(text) to anon, authenticated;

/** A signed-in friend claims the code they arrived with. First code wins; never your own; not once closed. */
create or replace function public.referral_claim(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  me  public.crm_clients;
  ref public.crm_clients;
begin
  if auth.uid() is null then return jsonb_build_object('ok', false, 'reason', 'signed_out'); end if;
  select * into ref from public.crm_clients where referral_code = upper(btrim(coalesce(p_code, '')));
  if ref.id is null then return jsonb_build_object('ok', false, 'reason', 'bad_code'); end if;
  select * into me from public.crm_clients where user_id = auth.uid();
  if me.id is null then return jsonb_build_object('ok', false, 'reason', 'no_client'); end if;
  if me.id = ref.id
     or (public.normalize_mobile(coalesce(me.phone, '')) <> '' and public.normalize_mobile(me.phone) = public.normalize_mobile(coalesce(ref.phone, ''))) then
    return jsonb_build_object('ok', false, 'reason', 'self');
  end if;
  if me.referred_by is not null then return jsonb_build_object('ok', me.referred_by = ref.id, 'reason', 'already'); end if;
  if me.status in ('closed_by_us', 'closed_outside') then return jsonb_build_object('ok', false, 'reason', 'closed'); end if;
  update public.crm_clients set referred_by = ref.id, referred_at = now() where id = me.id;
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (me.id, '', 'system', 'Referred by ' || coalesce(nullif(btrim(ref.name), ''), 'a past client') || ' · ₹1,000 off brokerage on closing',
          jsonb_build_object('source', 'referral', 'referrer_id', ref.id));
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.referral_claim(text) from public, anon;
grant execute on function public.referral_claim(text) to authenticated;

-- ── CRM ──────────────────────────────────────────────────────────────────────

/** The client's moved-in link (token) and referral code, made on first ask. */
create or replace function public.crm_feedback_link(p_client uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare c public.crm_clients;
begin
  if not public.has_admin_scope('crm.clients.write') then raise exception 'not allowed' using errcode = '42501'; end if;
  c := public.moved_in_ensure_codes(p_client);
  if c.id is null then raise exception 'No such client' using errcode = '22023'; end if;
  return jsonb_build_object('token', c.feedback_token, 'referral_code', c.referral_code,
                            'first_name', public.moved_in_first_name(c.name), 'phone', coalesce(c.phone, ''));
end;
$$;
revoke all on function public.crm_feedback_link(uuid) from public, anon;
grant execute on function public.crm_feedback_link(uuid) to authenticated;

create or replace function public.crm_feedback_reopen(p_client uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.has_admin_scope('crm.clients.write') then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.client_feedback
     set locked = false, reopened_at = now(), reopened_by = coalesce(auth.jwt() ->> 'email', '')
   where client_id = p_client;
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (p_client, coalesce(auth.jwt() ->> 'email', ''), 'system', 'Feedback reopened — they can answer again',
          jsonb_build_object('source', 'moved_in_feedback'));
end;
$$;
revoke all on function public.crm_feedback_reopen(uuid) from public, anon;
grant execute on function public.crm_feedback_reopen(uuid) to authenticated;

/** Every response (newest first) plus the averages, for the CRM Feedback section. */
create or replace function public.crm_feedback_list(p_city text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare out jsonb;
begin
  if not public.is_crm_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  with f as (
    select fb.*, c.name, c.phone, coalesce(nullif(fb.city, ''), c.city, '') as fcity,
           coalesce(nullif(btrim(b.name), ''), '') as partner_name
      from public.client_feedback fb
      join public.crm_clients c on c.id = fb.client_id
      left join public.broker_partners b on b.user_id = fb.partner_id
     where public.crm_city_ok(coalesce(nullif(fb.city, ''), c.city, 'Bengaluru'))
       and (nullif(p_city, '') is null or coalesce(nullif(fb.city, ''), c.city, '') = p_city)
  )
  select jsonb_build_object(
    'summary', (select jsonb_build_object(
        'count', count(*),
        'speed', round(avg(speed), 2), 'coordination', round(avg(coordination), 2),
        'understanding', round(avg(understanding), 2), 'partner', round(avg(partner_rating), 2),
        'recommend', jsonb_build_object(
            'moveazy', count(*) filter (where recommend = 'moveazy'),
            'ground_brokers', count(*) filter (where recommend = 'ground_brokers'),
            'housing', count(*) filter (where recommend = 'housing'),
            'nobroker', count(*) filter (where recommend = 'nobroker'),
            'none', count(*) filter (where recommend = 'none')),
        'lost', coalesce((select jsonb_object_agg(lost_reason, n) from (
            select lost_reason, count(*) n from f where lost_reason <> '' group by lost_reason) l), '{}'::jsonb))
      from f),
    'partners', coalesce((select jsonb_agg(jsonb_build_object('id', partner_id, 'name', partner_name,
                                                              'avg', round(a, 2), 'n', n) order by n desc)
        from (select partner_id, max(partner_name) partner_name, avg(partner_rating) a, count(*) n
                from f where partner_rating is not null group by partner_id) p), '[]'::jsonb),
    'rows', coalesce((select jsonb_agg(jsonb_build_object(
        'client_id', client_id, 'name', coalesce(name, ''), 'phone', coalesce(phone, ''), 'city', fcity,
        'closed_status', closed_status, 'speed', speed, 'coordination', coordination,
        'understanding', understanding, 'partner_rating', partner_rating, 'partner_name', partner_name,
        'recommend', recommend, 'lost_reason', lost_reason, 'lost_other', lost_other, 'comment', comment,
        'locked', locked, 'submitted_at', submitted_at) order by submitted_at desc) from f), '[]'::jsonb)
  ) into out;
  return out;
end;
$$;
revoke all on function public.crm_feedback_list(text) from public, anon;
grant execute on function public.crm_feedback_list(text) to authenticated;

create or replace function public.crm_referral_payouts()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_crm_staff() then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', rp.id, 'amount', rp.amount, 'status', rp.status, 'upi', coalesce(nullif(rp.upi, ''), r.referral_upi, ''),
        'created_at', rp.created_at, 'paid_at', rp.paid_at, 'paid_by', rp.paid_by,
        'referrer_id', r.id, 'referrer_name', coalesce(r.name, ''), 'referrer_phone', coalesce(r.phone, ''),
        'friend_id', f.id, 'friend_name', coalesce(f.name, ''), 'friend_phone', coalesce(f.phone, ''),
        'city', coalesce(f.city, '')) order by (rp.status = 'pending') desc, rp.created_at desc)
      from public.referral_payouts rp
      join public.crm_clients r on r.id = rp.referrer_id
      join public.crm_clients f on f.id = rp.friend_id
     where public.crm_city_ok(coalesce(f.city, 'Bengaluru'))), '[]'::jsonb);
end;
$$;
revoke all on function public.crm_referral_payouts() from public, anon;
grant execute on function public.crm_referral_payouts() to authenticated;

/** Money: the super admin ticks a payout Paid (or back to pending). */
create or replace function public.crm_referral_mark_paid(p_id uuid, p_paid boolean default true)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare rp public.referral_payouts;
begin
  if not public.is_super_admin() then raise exception 'Only the super admin can mark referral money paid' using errcode = '42501'; end if;
  update public.referral_payouts
     set status = case when p_paid then 'paid' else 'pending' end,
         paid_at = case when p_paid then now() else null end,
         paid_by = case when p_paid then coalesce(auth.jwt() ->> 'email', '') else '' end
   where id = p_id returning * into rp;
  if rp.id is null then raise exception 'No such payout' using errcode = '22023'; end if;
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (rp.referrer_id, coalesce(auth.jwt() ->> 'email', ''), 'system',
          case when p_paid then 'Referral ₹' || rp.amount::int || ' paid' else 'Referral payout set back to pending' end,
          jsonb_build_object('source', 'referral', 'payout_id', rp.id));
end;
$$;
revoke all on function public.crm_referral_mark_paid(uuid, boolean) from public, anon;
grant execute on function public.crm_referral_mark_paid(uuid, boolean) to authenticated;

/** The team sets (or clears) who referred a client — a friend who just called. */
create or replace function public.crm_set_referred_by(p_client uuid, p_referrer uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare rname text;
begin
  if not public.has_admin_scope('crm.clients.write') then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_referrer = p_client then raise exception 'A client cannot refer themselves' using errcode = '22023'; end if;
  if p_referrer is not null and not exists (select 1 from public.crm_clients where id = p_referrer) then
    raise exception 'No such referrer' using errcode = '22023';
  end if;
  update public.crm_clients set referred_by = p_referrer, referred_at = case when p_referrer is null then null else now() end
   where id = p_client;
  select coalesce(nullif(btrim(name), ''), 'a past client') into rname from public.crm_clients where id = p_referrer;
  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (p_client, coalesce(auth.jwt() ->> 'email', ''), 'system',
          case when p_referrer is null then 'Referral removed' else 'Referred by ' || rname || ' (set by the team)' end,
          jsonb_build_object('source', 'referral', 'referrer_id', p_referrer));
end;
$$;
revoke all on function public.crm_set_referred_by(uuid, uuid) from public, anon;
grant execute on function public.crm_set_referred_by(uuid, uuid) to authenticated;

commit;
