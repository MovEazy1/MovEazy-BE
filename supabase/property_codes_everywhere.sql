-- The human property code (BLR-HSR-00142) works wherever the MZ- id does.
--
--   · property_codes_for(ids): the code of each flat, for screens whose own
--     reads only carry property_id (partner app, owner app, moved-in page).
--   · crm_clients.closed_property_id: a code typed on Mark closed, or in an
--     imported sheet, is saved as the flat's property_id — so the moved-in
--     page, payments and broker totals all find the flat.
--   · owner_admin_link_property takes either.
--
-- Run after property_codes.sql, owner_schema.sql and crm_schema.sql. Safe to re-run.

begin;

/** property_id → code. Both are already in public links; nothing else is returned. */
create or replace function public.property_codes_for(p_ids text[])
returns table (property_id text, code text)
language sql
stable
security definer
set search_path = public
as $$
  select i.property_id, i.code
    from public.inventory i
   where i.property_id = any (p_ids[1:1000])
     and coalesce(i.code, '') <> '';
$$;
revoke all on function public.property_codes_for(text[]) from public;
grant execute on function public.property_codes_for(text[]) to anon, authenticated;

/** A flat's code saved on a deal becomes its property_id; anything else ("2 BHK") stays as typed. */
create or replace function public.crm_clients_closed_flat()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(btrim(new.closed_property_id), '') <> '' then
    new.closed_property_id := coalesce(public.property_id_for(upper(btrim(new.closed_property_id))), new.closed_property_id);
  end if;
  return new;
end;
$$;
revoke all on function public.crm_clients_closed_flat() from public, anon, authenticated;
drop trigger if exists crm_clients_closed_flat on public.crm_clients;
create trigger crm_clients_closed_flat before insert or update of closed_property_id on public.crm_clients
  for each row execute function public.crm_clients_closed_flat();

-- Deals already closed with a code.
update public.crm_clients c
   set closed_property_id = i.property_id
  from public.inventory i
 where coalesce(i.code, '') <> ''
   and upper(btrim(c.closed_property_id)) = upper(i.code);

create or replace function public.owner_admin_link_property(p_property text, p_user uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  pid text := public.property_id_for(upper(trim(p_property)));
begin
  if not public.has_admin_scope('inventory.ops') then
    raise exception 'Not allowed.' using errcode = '42501';
  end if;
  if pid is null then
    raise exception 'No listing with that id.' using errcode = '22023';
  end if;
  if not exists (select 1 from public.owner_accounts o where o.user_id = p_user) then
    raise exception 'That person has not signed up as an owner yet.' using errcode = '22023';
  end if;
  insert into public.owner_property_links (property_id, owner_id, linked_by)
  values (pid, p_user, lower(coalesce(auth.jwt() ->> 'email', '')))
  on conflict (property_id) do update
     set owner_id = excluded.owner_id, linked_by = excluded.linked_by, linked_at = now();
end;
$$;

commit;
