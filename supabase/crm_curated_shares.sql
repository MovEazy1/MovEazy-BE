-- ─────────────────────────────────────────────────────────────────────────────
-- Curated shares: one link carrying the whole shortlist, not 23 links.
--
-- Run once in the Supabase SQL editor, after crm_schema.sql and
-- crm_share_tracking.sql. Idempotent.
--
-- Sending 23 properties used to mean pasting 23 tracked links into one WhatsApp
-- message. Nobody taps 23 links, and the ones they do tap arrive with no sense
-- of the set they came from. A curated share is the set itself: one row, one
-- token, one link. The recipient swipes through it the same way they swiped
-- the first five, and every swipe comes back here — so "did not like" and
-- "visit scheduled" are facts the CRM holds rather than things an agent has to
-- ask about and type in.
--
-- The recipient is signed out when they tap a WhatsApp link, so all three
-- entry points are security-definer functions taking the opaque token. They can
-- only ever touch the one client and the one property set that token names.
-- ─────────────────────────────────────────────────────────────────────────────

create table if not exists public.crm_curated_shares (
  id            uuid primary key default gen_random_uuid(),
  client_id     uuid not null references public.crm_clients(id) on delete cascade,
  token         text not null unique,
  property_ids  text[] not null default '{}',
  shared_by     text default '',
  agent_name    text default '',
  created_at    timestamptz not null default now(),
  opened_at     timestamptz,
  last_opened_at timestamptz,
  open_count    int not null default 0
);

create index if not exists crm_curated_shares_client_idx
  on public.crm_curated_shares (client_id, created_at desc);

alter table public.crm_curated_shares enable row level security;

drop policy if exists "crm read curated shares" on public.crm_curated_shares;
create policy "crm read curated shares"
  on public.crm_curated_shares for select
  to authenticated
  using (public.is_crm_staff());

drop policy if exists "crm write curated shares" on public.crm_curated_shares;
create policy "crm write curated shares"
  on public.crm_curated_shares for all
  to authenticated
  using (public.has_admin_scope('crm.clients.write'))
  with check (public.has_admin_scope('crm.clients.write'));

grant select, insert, update, delete on public.crm_curated_shares to authenticated;

-- A visit the client booked themselves is a different fact from "shortlisted",
-- and the pane that reads this column is what an agent works from.
alter table public.crm_shortlists drop constraint if exists crm_shortlists_status_check;
alter table public.crm_shortlists add constraint crm_shortlists_status_check
  check (status in ('shortlisted','shared','liked','okay','disliked','visited','visit_scheduled','rejected'));

-- Which curated batch a reply came from, so the CRM can say "of the 23 you
-- sent on Tuesday, she liked 4" rather than only ever showing a flat list.
alter table public.crm_shortlists add column if not exists curated_share_id uuid
  references public.crm_curated_shares(id) on delete set null;
alter table public.crm_shortlists add column if not exists reacted_at timestamptz;
-- The visit they booked from the link: whoever's account they signed in with,
-- the list shows it when it is opened again (no foreign key: a cancelled
-- booking is deleted, and the list then simply offers the times again).
alter table public.crm_shortlists add column if not exists visit_booking_id uuid;

-- "Ask MovEazy to arrange my visits" and "Ask for more flats" at the end of the list.
alter table public.crm_curated_shares add column if not exists visit_help_at timestamptz;
alter table public.crm_curated_shares add column if not exists more_asked_at timestamptz;

-- ─────────────────────────────────────────────────────────────────────────────
-- What a client said about a flat stands.
--
-- Every way of sending a list (the curate screen, the matches pane, the
-- priority sheet) writes 'shared' on the flat's row. On a flat they had already
-- answered, that wiped the like or dislike back to "Sent, no reply yet". The
-- rule lives here, once, for all of them.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.crm_shortlists_keep_answer()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.status = 'shared' and old.status in ('liked', 'disliked', 'okay', 'visited', 'visit_scheduled') then
    new.status := old.status;
  end if;
  return new;
end;
$$;
revoke all on function public.crm_shortlists_keep_answer() from public, anon, authenticated;
drop trigger if exists crm_shortlists_keep_answer on public.crm_shortlists;
create trigger crm_shortlists_keep_answer before update of status on public.crm_shortlists
  for each row execute function public.crm_shortlists_keep_answer();

-- Answers already lost that way, put back from the client's own timeline. Only
-- an answer sets reacted_at, so 'shared' with one is always a wiped answer.
do $$
declare
  learns boolean := exists (select 1 from pg_trigger where tgrelid = 'public.crm_shortlists'::regclass and tgname = 'guide_learn');
begin
  -- It was learned from when they said it.
  if learns then alter table public.crm_shortlists disable trigger guide_learn; end if;
  update public.crm_shortlists sl set status = a.status
    from (select distinct on (x.client_id, x.meta ->> 'property_id') x.client_id, x.meta ->> 'property_id' as property_id,
                 case x.meta ->> 'reaction' when 'like' then 'liked' when 'dislike' then 'disliked' else 'okay' end as status
            from public.crm_activities x
           where x.type = 'shortlist' and x.meta ->> 'reaction' in ('like', 'dislike', 'okay')
           order by x.client_id, x.meta ->> 'property_id', x.created_at desc) a
   where sl.client_id = a.client_id and sl.property_id = a.property_id and sl.status = 'shared' and sl.reacted_at is not null;
  if learns then alter table public.crm_shortlists enable trigger guide_learn; end if;
end $$;

-- ─────────────────────────────────────────────────────────────────────────────
-- A client's visits among these flats: { property_id: { slot_at, status } },
-- status requested (no time yet) | booked | partner (someone is assigned to
-- show it) | done. Booked from the link by any account, or by their own.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.curated_visits(p_client uuid, p_ids text[])
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  out  jsonb;
  live jsonb := '{}'::jsonb;
begin
  select coalesce(jsonb_object_agg(v.property_id, jsonb_build_object('slot_at', v.slot_at,
           'status', case when v.status = 'done' then 'done' when v.slot_at is null or v.status = 'preference' then 'requested' else 'booked' end)), '{}'::jsonb)
    into out
    from (select distinct on (b.property_id) b.property_id, b.slot_at, b.status
            from public.visit_bookings b
           where b.property_id = any (p_ids) and coalesce(b.status, '') <> 'cancelled'
             and (b.id in (select sl.visit_booking_id from public.crm_shortlists sl
                            where sl.client_id = p_client and sl.visit_booking_id is not null)
                  or b.user_id = (select c.user_id from public.crm_clients c where c.id = p_client))
           order by b.property_id, b.slot_at desc nulls last) v;
  if to_regclass('public.partner_live_visits') is not null then
    select coalesce(jsonb_object_agg(v.property_id, jsonb_build_object('slot_at', v.visit_at,
             'status', case when v.status = 'done' then 'done' else 'partner' end)), '{}'::jsonb)
      into live
      from (select distinct on (l.property_id) l.property_id, l.visit_at, l.status
              from public.partner_live_visits l
             where l.client_id = p_client and l.property_id = any (p_ids) and l.status <> 'cancelled'
             order by l.property_id, l.created_at desc) v;
  end if;
  return out || live;
end;
$$;
revoke all on function public.curated_visits(uuid, text[]) from public, anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- Opening the link.
--
-- Returns the property ids in the order the agent picked them, plus whatever
-- the client has already said about each, so a half-finished swipe session
-- resumes where it stopped instead of starting over.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.curated_share_open(token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  share public.crm_curated_shares;
  first_open boolean;
  reactions jsonb;
begin
  if token is null or length(token) < 8 then
    return jsonb_build_object('ok', false);
  end if;

  select * into share from public.crm_curated_shares s where s.token = curated_share_open.token;
  if share.id is null then
    return jsonb_build_object('ok', false);
  end if;

  first_open := share.opened_at is null;

  update public.crm_curated_shares
     set open_count = open_count + 1,
         opened_at = coalesce(opened_at, now()),
         last_opened_at = now()
   where id = share.id;

  if first_open then
    insert into public.crm_activities (client_id, actor_email, type, body, meta)
    values (
      share.client_id, '', 'system',
      'Opened the shortlist you sent · ' || coalesce(array_length(share.property_ids, 1), 0) || ' homes',
      jsonb_build_object('curated_share_id', share.id, 'via', 'curated_link')
    );
  end if;

  select coalesce(jsonb_object_agg(sl.property_id, sl.status), '{}'::jsonb)
    into reactions
    from public.crm_shortlists sl
   where sl.client_id = share.client_id
     and sl.property_id = any (share.property_ids);

  return jsonb_build_object(
    'ok', true,
    'client_name', (select coalesce(c.name, '') from public.crm_clients c where c.id = share.client_id),
    'agent_name', coalesce(share.agent_name, ''),
    'shared_at', share.created_at,
    'property_ids', to_jsonb(share.property_ids),
    'reactions', reactions,
    'visits', public.curated_visits(share.client_id, share.property_ids),
    'visit_help_at', share.visit_help_at,
    'more_asked_at', share.more_asked_at
  );
end;
$$;

revoke all on function public.curated_share_open(text) from public;
grant execute on function public.curated_share_open(text) to anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- A swipe.
--
-- Left is 'disliked', right is 'liked'. Written straight onto the shortlist
-- row, and mirrored into listing_reactions when the client has an account —
-- the recommendation engine should learn from a swipe on a shared link exactly
-- as it learns from one in the app.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.curated_share_react(
  token text,
  p_property_id text,
  p_reaction text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  share public.crm_curated_shares;
  said text;
  was public.crm_shortlists;
  uid uuid;
begin
  if token is null or length(token) < 8 or p_property_id is null then
    return jsonb_build_object('ok', false);
  end if;

  said := case p_reaction
              when 'like' then 'liked'
              when 'dislike' then 'disliked'
              when 'okay' then 'okay'
              else null
            end;
  if said is null then
    return jsonb_build_object('ok', false);
  end if;

  select * into share from public.crm_curated_shares s where s.token = curated_share_react.token;
  -- Any flat we ever sent this client: opened without the link (/curated), the
  -- page shows every list of theirs under the newest one's token.
  if share.id is null or not exists (select 1 from public.crm_curated_shares s
                                      where s.client_id = share.client_id and p_property_id = any (s.property_ids)) then
    return jsonb_build_object('ok', false);
  end if;

  -- The page sends an answer again until it hears back: the same one twice is one answer.
  select * into was from public.crm_shortlists sl where sl.client_id = share.client_id and sl.property_id = p_property_id for update;
  if was.reacted_at is not null and (was.status = said or was.status in ('visit_scheduled', 'visited')) then
    return jsonb_build_object('ok', true, 'status', was.status);
  end if;

  -- A booked visit outranks a swipe: someone who liked a flat enough to book it
  -- must not be downgraded to 'liked' by a later idle swipe through the deck.
  insert into public.crm_shortlists (client_id, property_id, status, curated_share_id, reacted_at)
  values (share.client_id, p_property_id, said, share.id, now())
  on conflict (client_id, property_id) do update
    set status = case when crm_shortlists.status in ('visit_scheduled', 'visited')
                      then crm_shortlists.status else excluded.status end,
        curated_share_id = coalesce(crm_shortlists.curated_share_id, excluded.curated_share_id),
        reacted_at = now();

  select c.user_id into uid from public.crm_clients c where c.id = share.client_id;
  if uid is not null and p_reaction in ('like', 'dislike') then
    insert into public.listing_reactions (user_id, property_id, reaction, source, updated_at)
    values (uid, p_property_id, p_reaction, 'curated_link', now())
    on conflict (user_id, property_id) do update
      set reaction = excluded.reaction, source = excluded.source, updated_at = now();
  end if;

  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (
    share.client_id, '', 'shortlist',
    case p_reaction
      when 'like' then 'Liked ' || p_property_id || ' on the shortlist link'
      when 'dislike' then 'Did not like ' || p_property_id || ' on the shortlist link'
      else 'Marked ' || p_property_id || ' okay on the shortlist link'
    end,
    jsonb_build_object('property_id', p_property_id, 'reaction', p_reaction, 'curated_share_id', share.id)
  );

  return jsonb_build_object('ok', true, 'status', said);
end;
$$;

revoke all on function public.curated_share_react(text, text, text) from public;
grant execute on function public.curated_share_react(text, text, text) to anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- A visit time picked on the list, signed in. → { slot_at, status }
--
-- The booking is the account's, like any other on the site (visit_bookings and
-- its triggers). The account they sign in with is often not linked to the
-- client we sent the list to, so the visit is written on that client too.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.curated_share_visit(token text, p_property_id text, p_slot timestamptz)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  share public.crm_curated_shares;
  c     public.crm_clients;
  prof  public.user_profiles;
  uid   uuid := auth.uid();
  mine  uuid;
  bid   uuid;
  moved boolean;
  when_tx text := to_char(p_slot at time zone 'Asia/Kolkata', 'DD Mon, HH12:MI AM');
begin
  if uid is null then raise exception 'Sign in to book your visit.' using errcode = '42501'; end if;
  select * into share from public.crm_curated_shares s where s.token = curated_share_visit.token;
  if share.id is null or not exists (select 1 from public.crm_curated_shares s
                                      where s.client_id = share.client_id and p_property_id = any (s.property_ids)) then
    raise exception 'This list isn''t available any more.' using errcode = '22023';
  end if;
  if not exists (select 1 from public.inventory i where i.property_id = p_property_id and i.status = 'published') then
    raise exception 'This flat was just rented out.' using errcode = '22023';
  end if;
  if p_slot is null or not public.visit_ad_slot_ok(p_property_id, p_slot) then
    raise exception 'That time isn''t available any more. Pick another one.' using errcode = '22023';
  end if;

  select * into c from public.crm_clients where id = share.client_id for update;
  select * into prof from public.user_profiles where id = uid;
  select id into mine from public.crm_clients where user_id = uid;
  -- Their own number or email on the account: it is them, so the two become one.
  if mine is null and c.user_id is null
     and ((right(regexp_replace(coalesce(prof.phone, ''), '\D', '', 'g'), 10) = right(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g'), 10)
           and length(regexp_replace(coalesce(c.phone, ''), '\D', '', 'g')) >= 10)
          or (coalesce(c.email, '') <> '' and lower(c.email) = lower(coalesce(prof.email, '')))) then
    update public.crm_clients set user_id = uid, updated_at = now() where id = c.id;
    mine := c.id;
  end if;

  moved := exists (select 1 from public.visit_bookings b where b.user_id = uid and b.property_id = p_property_id and b.slot_at is not null);
  insert into public.visit_bookings as b (user_id, property_id, slot_at, kind, group_id, amount, status)
  values (uid, p_property_id, p_slot, 'individual', null, 0, 'scheduled')
  on conflict (user_id, property_id) do update
    set slot_at = excluded.slot_at, kind = 'individual', group_id = null, amount = 0, status = 'scheduled'
  returning b.id into bid;

  insert into public.crm_shortlists (client_id, property_id, status, curated_share_id, reacted_at, visit_booking_id)
  values (c.id, p_property_id, 'visit_scheduled', share.id, now(), bid)
  on conflict (client_id, property_id) do update
    set status = 'visit_scheduled', visit_booking_id = excluded.visit_booking_id,
        reacted_at = case when crm_shortlists.status = 'visit_scheduled' and crm_shortlists.reacted_at is not null
                          then crm_shortlists.reacted_at else now() end;

  if mine is distinct from c.id then
    update public.crm_clients set status = 'visit_pending', updated_at = now()
     where id = c.id and status not in ('closed_by_us', 'closed_outside');
    insert into public.crm_activities (client_id, actor_email, type, body, meta)
    values (c.id, '', 'visit',
            case when moved then 'Moved their visit · ' else 'Booked a visit · ' end || p_property_id || ' · ' || when_tx || ' · on the shortlist link, signed in as '
              || coalesce(nullif(concat_ws(' · ', nullif(btrim(prof.name), ''), nullif(prof.phone, ''), nullif(prof.email, '')), ''), 'another account'),
            jsonb_build_object('property_id', p_property_id, 'slot_at', p_slot, 'curated_share_id', share.id, 'booking_id', bid));
  end if;
  return jsonb_build_object('slot_at', p_slot, 'status', 'booked');
end;
$$;
revoke all on function public.curated_share_visit(text, text, timestamptz) from public, anon;
grant execute on function public.curated_share_visit(text, text, timestamptz) to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- "Ask MovEazy to arrange my visits" ('visits') or "Ask for more flats"
-- ('more'): on the client's timeline, and an alert to whoever sent the list
-- and the super admin. Asked again within an hour, it is the same ask.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.curated_share_ask(token text, p_kind text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  share public.crm_curated_shares;
  c     public.crm_clients;
  last  timestamptz;
  ids   text[];
  flats text;
  head  text;
begin
  if p_kind is null or p_kind not in ('visits', 'more') then return jsonb_build_object('ok', false); end if;
  select * into share from public.crm_curated_shares s where s.token = curated_share_ask.token for update;
  if share.id is null then return jsonb_build_object('ok', false); end if;
  last := case p_kind when 'visits' then share.visit_help_at else share.more_asked_at end;
  if last > now() - interval '1 hour' then return jsonb_build_object('ok', true, 'at', last); end if;

  update public.crm_curated_shares set
    visit_help_at = case when p_kind = 'visits' then now() else visit_help_at end,
    more_asked_at = case when p_kind = 'more' then now() else more_asked_at end
   where id = share.id;
  select * into c from public.crm_clients where id = share.client_id;
  select coalesce(array_agg(sl.property_id order by sl.reacted_at), '{}') into ids
    from public.crm_shortlists sl
   where sl.client_id = share.client_id and sl.status in ('liked', 'visit_scheduled');
  flats := case when cardinality(ids) > 0 then ' · liked ' || array_to_string(ids, ', ') else ' · liked none so far' end;
  head := case p_kind when 'visits' then 'Asked MovEazy to arrange visits' else 'Asked for more flats' end;

  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (share.client_id, '', case p_kind when 'visits' then 'visit' else 'shortlist' end, head || flats,
          jsonb_build_object('curated_share_id', share.id, 'ask', p_kind, 'property_ids', to_jsonb(ids)));
  insert into public.crm_notifications (for_email, type, title, body, client_id)
  select distinct e, 'curated', coalesce(nullif(btrim(c.name), ''), 'A client') || case p_kind when 'visits' then ' wants visits arranged' else ' wants more flats' end,
         concat_ws(' · ', nullif(c.phone, ''), head) || flats, share.client_id
    from unnest(array['yatharth200018@gmail.com', lower(btrim(coalesce(share.shared_by, '')))]) e
   where e like '%@%';
  return jsonb_build_object('ok', true, 'at', now());
end;
$$;
revoke all on function public.curated_share_ask(text, text) from public;
grant execute on function public.curated_share_ask(text, text) to anon, authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- The same shortlist, for a signed-in client who came back without the link.
--
-- Everything the team has ever shared with them, newest batch first. Their own
-- account is the key, so there is no token to leak and nothing to guess.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.my_curated_properties()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  cid uuid;
  ids text[];
  reactions jsonb;
  tok text;
  help timestamptz;
  more timestamptz;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false);
  end if;

  select id into cid from public.crm_clients where user_id = auth.uid();
  if cid is null then
    return jsonb_build_object('ok', true, 'property_ids', '[]'::jsonb, 'reactions', '{}'::jsonb);
  end if;

  -- Order matters: this is a deck someone swipes, and the agent picked the
  -- sequence. Newest batch first, in the order it was sent, then older batches,
  -- then anything shared one-off before curated shares existed. array_agg over
  -- a plain union would have sorted them by id, which is nobody's order.
  select array_agg(pid order by rank, seq) into ids
    from (
      select distinct on (pid) pid, rank, seq
        from (
          select p.pid,
                 row_number() over (order by s.created_at desc) as rank,
                 p.ord as seq
            from public.crm_curated_shares s
            cross join lateral unnest(s.property_ids) with ordinality as p(pid, ord)
           where s.client_id = cid
          union all
          select sl.property_id, 1000000, extract(epoch from sl.created_at)::bigint
            from public.crm_shortlists sl
           where sl.client_id = cid
             and sl.status in ('shared','liked','okay','disliked','visited','visit_scheduled','shortlisted')
        ) everything
       order by pid, rank, seq
    ) ranked;

  select token, visit_help_at, more_asked_at into tok, help, more
    from public.crm_curated_shares
   where client_id = cid
   order by created_at desc
   limit 1;

  select coalesce(jsonb_object_agg(sl.property_id, sl.status), '{}'::jsonb)
    into reactions
    from public.crm_shortlists sl
   where sl.client_id = cid;

  return jsonb_build_object(
    'ok', true,
    'token', coalesce(tok, ''),
    'property_ids', to_jsonb(coalesce(ids, '{}'::text[])),
    'reactions', reactions,
    'visits', public.curated_visits(cid, coalesce(ids, '{}'::text[])),
    'visit_help_at', help,
    'more_asked_at', more
  );
end;
$$;

revoke all on function public.my_curated_properties() from public;
grant execute on function public.my_curated_properties() to authenticated;

-- ─────────────────────────────────────────────────────────────────────────────
-- A booked visit now says so on the shortlist row.
--
-- crm_visit_sync.sql already files the booking into the timeline and moves the
-- client along; this replaces its "leave whatever status is there" insert so an
-- agent scanning the shared set sees which of the 23 turned into a visit.
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.crm_record_visit_booking()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  cid uuid;
  slot_label text;
begin
  if new.user_id is null then
    return new;
  end if;

  select id into cid from public.crm_clients where user_id = new.user_id;

  if cid is null then
    insert into public.crm_clients (user_id, name, phone, email, source, status)
    select
      p.id,
      coalesce(nullif(p.name, ''), split_part(p.email, '@', 1)),
      coalesce(p.phone, ''),
      p.email,
      'app',
      'visit_pending'
    from public.user_profiles p
    where p.id = new.user_id
    on conflict (user_id) do nothing
    returning id into cid;

    if cid is null then
      select id into cid from public.crm_clients where user_id = new.user_id;
    end if;
  end if;

  if cid is null then
    return new;
  end if;

  slot_label := coalesce(
    to_char(new.slot_at at time zone 'Asia/Kolkata', 'DD Mon, HH12:MI AM'),
    'NO TIME SET — needs scheduling'
  );

  update public.crm_clients
     set status = 'visit_pending',
         updated_at = now()
   where id = cid
     and status not in ('closed_by_us', 'closed_outside');

  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (
    cid,
    '',
    'visit',
    case
      when new.slot_at is null
        then 'Wants a visit · ' || new.property_id || ' · ' || slot_label
      else 'Booked a visit · ' || new.property_id || ' · ' || slot_label
    end,
    jsonb_build_object(
      'property_id', new.property_id,
      'slot_at', new.slot_at,
      'kind', new.kind,
      'needs_scheduling', new.slot_at is null
    )
  );

  if new.slot_at is null then
    insert into public.crm_notifications (for_email, type, title, body, client_id)
    values (
      'yatharth200018@gmail.com',
      'visit',
      'Visit needs a time',
      'A tenant asked for the next available slot on ' || new.property_id ||
      ' — the lister has published no visit times.',
      cid
    );
  end if;

  -- 'visit_scheduled' overwrites a like or a dislike, because it is the newer
  -- and stronger signal — the one an agent should act on.
  insert into public.crm_shortlists (client_id, property_id, status, reacted_at)
  values (cid, new.property_id, 'visit_scheduled', now())
  on conflict (client_id, property_id) do update
    set status = 'visit_scheduled', reacted_at = now();

  return new;
end;
$$;

drop trigger if exists on_visit_booking_crm on public.visit_bookings;
create trigger on_visit_booking_crm
  after insert or update of slot_at on public.visit_bookings
  for each row
  execute function public.crm_record_visit_booking();
