-- ─────────────────────────────────────────────────────────────────────────────
-- The brokers between MovEazy and a flat's owner, and how the brokerage is split.
--
-- Run in the Supabase SQL editor AFTER crm_property_internal.sql,
-- crm_payments.sql, multi_city.sql, crm_mark_broker.sql, city_inventory_head.sql
-- and crm_priority_sheet.sql. Safe to re-run.
--
--   inventory_brokers   a flat's chain, up to four. Position 1 is who we talk to;
--                       each next one is the previous one's contact; the last one
--                       is in touch with the owner. share_pct is that broker's
--                       part of the brokerage; MovEazy keeps the rest of the 100.
--                       inventory_private.broker_id stays Broker 1.
--   crm_deal_shares     what each broker earns on one closed deal, copied when it
--                       closes, so later changes to the flat never touch it; and
--                       whether they have been paid.
--   crm_clients         brokerage_total is the whole brokerage; brokerage_amount
--                       stays what it was, MovEazy's own part.
--
-- After the super admin approves a payment, only they can change its split.
-- Staff only: no tenant, partner or calling executive reads either table.
-- ─────────────────────────────────────────────────────────────────────────────

begin;

/** What a broker at a position earns by default (FE src/lib/brokerSplit.js has the same numbers). */
create or replace function public.crm_default_share(p_position int, p_count int)
returns numeric
language sql
immutable
as $$
  select case p_count
    when 1 then 50
    when 2 then case p_position when 1 then 30 else 40 end
    when 3 then 25
    when 4 then 20
    else 0 end::numeric;
$$;

/* ── A flat's chain ────────────────────────────────────────────────────────── */

create table if not exists public.inventory_brokers (
  property_id text not null references public.inventory (property_id) on delete cascade,
  position    int  not null check (position between 1 and 4),
  broker_id   uuid not null references public.crm_brokers (id) on delete restrict,
  share_pct   numeric(5,2) not null check (share_pct between 0 and 100),
  created_at  timestamptz not null default now(),
  primary key (property_id, position),
  unique (property_id, broker_id)
);
create index if not exists inventory_brokers_broker_idx on public.inventory_brokers (broker_id);

alter table public.inventory_brokers enable row level security;
drop policy if exists "staff read flat brokers" on public.inventory_brokers;
create policy "staff read flat brokers" on public.inventory_brokers for select to authenticated
  using ((select public.is_crm_staff()));
revoke all on public.inventory_brokers from public, anon, authenticated;
grant select on public.inventory_brokers to authenticated;

/** Save a flat's whole chain, in order: [{ broker_id, pct }]. [] clears it. */
create or replace function public.crm_flat_brokers_save(p_property text, p_chain jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  list jsonb := coalesce(p_chain, '[]'::jsonb);
  n    int := jsonb_array_length(list);
begin
  if not public.has_admin_scope('crm.properties.write') then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  if n > 4 then raise exception 'A flat can have up to 4 brokers.' using errcode = '22023'; end if;
  if (select coalesce(sum((e ->> 'pct')::numeric), 0) from jsonb_array_elements(list) e) > 100 then
    raise exception 'The brokers'' shares add up to more than 100%%.' using errcode = '22023';
  end if;

  delete from public.inventory_brokers where property_id = p_property;
  insert into public.inventory_brokers (property_id, position, broker_id, share_pct)
  select p_property, x.i::int, (x.e ->> 'broker_id')::uuid,
         coalesce((x.e ->> 'pct')::numeric, public.crm_default_share(x.i::int, n))
    from jsonb_array_elements(list) with ordinality x(e, i);

  -- Broker 1 is the flat's broker everywhere else (partner app hand-over, "Property via").
  if n > 0 then
    insert into public.inventory_private as ip (property_id, source, broker_id)
    values (p_property, 'broker', (list -> 0 ->> 'broker_id')::uuid)
    on conflict (property_id) do update set source = 'broker', broker_id = excluded.broker_id
      where ip.broker_id is distinct from excluded.broker_id or ip.source <> 'broker';
  else
    update public.inventory_private set broker_id = null where property_id = p_property and broker_id is not null;
  end if;
end;
$$;

/** Broker 1 changed on its own (a CRM tab opened before the chain existed): the old chain no longer holds. */
create or replace function public.inventory_private_chain()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  cur uuid;
begin
  select broker_id into cur from public.inventory_brokers where property_id = new.property_id and position = 1;
  if cur is not distinct from new.broker_id then return new; end if;
  delete from public.inventory_brokers where property_id = new.property_id;
  if new.broker_id is not null then
    insert into public.inventory_brokers (property_id, position, broker_id, share_pct)
    values (new.property_id, 1, new.broker_id, public.crm_default_share(1, 1));
  end if;
  return new;
end;
$$;
drop trigger if exists inventory_private_chain on public.inventory_private;
create trigger inventory_private_chain after insert or update of broker_id on public.inventory_private
  for each row execute function public.inventory_private_chain();

-- Flats that already name a broker: that is their Broker 1.
insert into public.inventory_brokers (property_id, position, broker_id, share_pct)
select ip.property_id, 1, ip.broker_id, public.crm_default_share(1, 1)
  from public.inventory_private ip
 where ip.broker_id is not null
   and not exists (select 1 from public.inventory_brokers b where b.property_id = ip.property_id)
on conflict do nothing;

/* ── A closed deal's split ─────────────────────────────────────────────────── */

alter table public.crm_clients add column if not exists brokerage_total numeric;

create table if not exists public.crm_deal_shares (
  id         uuid primary key default gen_random_uuid(),
  client_id  uuid not null references public.crm_clients (id) on delete cascade,
  position   int  not null check (position between 1 and 4),
  broker_id  uuid not null references public.crm_brokers (id) on delete restrict,
  share_pct  numeric(5,2) not null check (share_pct between 0 and 100),
  amount     numeric,
  paid_at    timestamptz,
  paid_by    text not null default '',
  updated_at timestamptz not null default now(),
  unique (client_id, position),
  unique (client_id, broker_id)
);
create index if not exists crm_deal_shares_broker_idx on public.crm_deal_shares (broker_id);

alter table public.crm_deal_shares enable row level security;
-- The client's own policies decide which deals: read through them.
drop policy if exists "staff read deal shares" on public.crm_deal_shares;
create policy "staff read deal shares" on public.crm_deal_shares for select to authenticated
  using ((select public.is_crm_staff()) and exists (select 1 from public.crm_clients c where c.id = client_id));
revoke all on public.crm_deal_shares from public, anon, authenticated;
grant select on public.crm_deal_shares to authenticated;

/** May the signed-in person edit this client? The same answer as crm_clients' update policies. */
create or replace function public.crm_can_edit_client(p_client uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.crm_clients c
     where c.id = p_client
       and (not public.is_crm_staff() or public.crm_city_ok(c.city))
       and ((public.has_admin_scope('crm.clients.write')
             and (public.has_admin_scope('crm.clients.read.all')
                  or (public.has_admin_scope('crm.clients.read.assigned')
                      and lower(coalesce(c.assigned_to, '')) = lower(coalesce(auth.jwt() ->> 'email', '')))
                  or (public.has_admin_scope('crm.clients.read.priority') and public.crm_client_is_priority(c.id))))
            or c.id in (select public.crm_exec_client_ids())));
$$;

/**
 * Save a closed deal's brokerage: the total, and each broker's part in order
 * ([{ broker_id, pct }]). p_shares null takes the flat's own chain, which is how
 * a calling executive closes without seeing a broker. MovEazy's part is what is
 * left, so the rupees always add up to the total. Returns the client's new
 * { brokerage_total, brokerage_amount }.
 */
create or replace function public.crm_deal_split_save(p_client uuid, p_total numeric, p_shares jsonb default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  actor text := lower(coalesce(auth.jwt() ->> 'email', ''));
  c     public.crm_clients;
  want  jsonb := p_shares;
  prev  jsonb;
  paid  jsonb;
  n     int;
  ours  numeric;
  bad   text;
begin
  if not public.crm_can_edit_client(p_client) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  select * into c from public.crm_clients where id = p_client for update;
  if c.status <> 'closed_by_us' then raise exception 'Only a deal closed by us has brokerage.' using errcode = '22023'; end if;
  if c.payment_status = 'approved' and not public.is_super_admin() then
    raise exception 'This payment is approved. Only the super admin can change its split.' using errcode = '42501';
  end if;
  if p_total < 0 then raise exception 'Brokerage can''t be negative.' using errcode = '22023'; end if;

  if want is null then
    select jsonb_agg(jsonb_build_object('broker_id', b.broker_id, 'pct', b.share_pct) order by b.position)
      into want
      from public.inventory_brokers b join public.inventory i on i.property_id = b.property_id
     where coalesce(btrim(c.closed_property_id), '') <> ''
       and (i.property_id = upper(btrim(c.closed_property_id)) or i.code = upper(btrim(c.closed_property_id)));
  end if;
  want := coalesce(want, '[]'::jsonb);
  n := jsonb_array_length(want);
  if n > 4 then raise exception 'A deal can have up to 4 brokers.' using errcode = '22023'; end if;
  if (select coalesce(sum((e ->> 'pct')::numeric), 0) from jsonb_array_elements(want) e) > 100 then
    raise exception 'The brokers'' shares add up to more than 100%%.' using errcode = '22023';
  end if;
  -- Each broker's rupees, whole.
  select coalesce(jsonb_agg(jsonb_build_object('broker_id', x.e ->> 'broker_id', 'pct', (x.e ->> 'pct')::numeric,
                                               'amount', round(p_total * (x.e ->> 'pct')::numeric / 100)) order by x.i), '[]'::jsonb)
    into want from jsonb_array_elements(want) with ordinality x(e, i);

  -- Money already handed over stays as it was recorded.
  select string_agg(b.name, ', ') into bad
    from public.crm_deal_shares s
    join public.crm_brokers b on b.id = s.broker_id
    left join jsonb_array_elements(want) w on (w ->> 'broker_id')::uuid = s.broker_id
   where s.client_id = p_client and s.paid_at is not null and (w ->> 'amount')::numeric is distinct from s.amount;
  if bad is not null then
    raise exception '% already marked paid. Undo that first to change their share.', bad using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('broker_id', broker_id, 'pct', share_pct, 'amount', amount) order by position), '[]'::jsonb),
         coalesce(jsonb_object_agg(broker_id, jsonb_build_object('at', paid_at, 'by', paid_by)) filter (where paid_at is not null), '{}'::jsonb)
    into prev, paid
    from public.crm_deal_shares where client_id = p_client;

  delete from public.crm_deal_shares where client_id = p_client;
  insert into public.crm_deal_shares (client_id, position, broker_id, share_pct, amount, paid_at, paid_by)
  select p_client, x.i::int, (x.e ->> 'broker_id')::uuid, (x.e ->> 'pct')::numeric, (x.e ->> 'amount')::numeric,
         (paid -> (x.e ->> 'broker_id') ->> 'at')::timestamptz, coalesce(paid -> (x.e ->> 'broker_id') ->> 'by', '')
    from jsonb_array_elements(want) with ordinality x(e, i);

  ours := p_total - (select coalesce(sum((e ->> 'amount')::numeric), 0) from jsonb_array_elements(want) e);
  update public.crm_clients set brokerage_total = p_total, brokerage_amount = ours, updated_at = now() where id = p_client;

  insert into public.crm_activities (client_id, actor_email, type, body, meta)
  values (p_client, actor, 'system',
          'Brokerage ' || coalesce('₹' || p_total::text, 'not set') || coalesce(' · MovEazy ₹' || ours::text, '')
            || case n when 0 then '' when 1 then ' · split with 1 broker' else ' · split with ' || n || ' brokers' end
            || case when c.payment_status = 'approved' then ' · changed after approval' else '' end,
          jsonb_build_object('kind', 'brokerage_split', 'total', p_total, 'shares', want,
            'before', jsonb_build_object('total', c.brokerage_total, 'moveazy', c.brokerage_amount, 'shares', prev)));

  return jsonb_build_object('brokerage_total', p_total, 'brokerage_amount', ours);
end;
$$;

/** A broker has been paid their share of a deal, or that was a mistake. Returns { paid_at, paid_by }. */
create or replace function public.crm_deal_share_paid(p_share uuid, p_paid boolean)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  actor text := lower(coalesce(auth.jwt() ->> 'email', ''));
  s     public.crm_deal_shares;
begin
  select * into s from public.crm_deal_shares where id = p_share for update;
  if not found or not public.is_crm_staff() or not public.crm_can_edit_client(s.client_id) then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  if p_paid and s.amount is null then raise exception 'Set the total brokerage first.' using errcode = '22023'; end if;
  if p_paid <> (s.paid_at is not null) then
    update public.crm_deal_shares
       set paid_at = case when p_paid then now() end, paid_by = case when p_paid then actor else '' end, updated_at = now()
     where id = p_share returning * into s;
    insert into public.crm_activities (client_id, actor_email, type, body, meta)
    select s.client_id, actor, 'system',
           b.name || case when p_paid then ' paid ₹' else ' no longer marked paid: ₹' end || s.amount::text,
           jsonb_build_object('kind', 'broker_payout', 'broker_id', s.broker_id, 'amount', s.amount, 'paid', p_paid)
      from public.crm_brokers b where b.id = s.broker_id;
  end if;
  return jsonb_build_object('paid_at', s.paid_at, 'paid_by', s.paid_by);
end;
$$;

/** An approved deal's brokerage moves only for the super admin, from any screen. */
create or replace function public.crm_clients_brokerage_lock()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if old.payment_status = 'approved'
     and (new.brokerage_amount is distinct from old.brokerage_amount or new.brokerage_total is distinct from old.brokerage_total)
     and coalesce(auth.jwt() ->> 'email', '') <> '' and not public.is_super_admin() then
    raise exception 'This payment is approved. Only the super admin can change its brokerage.' using errcode = '42501';
  end if;
  return new;
end;
$$;
drop trigger if exists crm_clients_brokerage_lock on public.crm_clients;
create trigger crm_clients_brokerage_lock before update of brokerage_amount, brokerage_total on public.crm_clients
  for each row execute function public.crm_clients_brokerage_lock();

/** A broker named on a flat or a deal stays in the directory (undoing a Broker mark would remove them). */
create or replace function public.crm_brokers_keep_used()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.inventory_brokers where broker_id = old.id)
     or exists (select 1 from public.crm_deal_shares where broker_id = old.id) then
    return null;
  end if;
  return old;
end;
$$;
drop trigger if exists crm_brokers_keep_used on public.crm_brokers;
create trigger crm_brokers_keep_used before delete on public.crm_brokers
  for each row execute function public.crm_brokers_keep_used();

revoke all on function public.crm_default_share(int, int) from public, anon;
revoke all on function public.crm_flat_brokers_save(text, jsonb) from public, anon;
revoke all on function public.inventory_private_chain() from public, anon, authenticated;
revoke all on function public.crm_can_edit_client(uuid) from public, anon, authenticated;
revoke all on function public.crm_deal_split_save(uuid, numeric, jsonb) from public, anon;
revoke all on function public.crm_deal_share_paid(uuid, boolean) from public, anon;
revoke all on function public.crm_clients_brokerage_lock() from public, anon, authenticated;
revoke all on function public.crm_brokers_keep_used() from public, anon, authenticated;
grant execute on function public.crm_flat_brokers_save(text, jsonb) to authenticated;
grant execute on function public.crm_deal_split_save(uuid, numeric, jsonb) to authenticated;
grant execute on function public.crm_deal_share_paid(uuid, boolean) to authenticated;

commit;
