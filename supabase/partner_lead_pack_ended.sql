-- The paid pack of 30 leads ended on 2026-12-28: partners can no longer buy leads.
-- The 10 free leads and Premium leads (a share on closure only) stay as they are.
--
-- Run after partner_moveazy_leads.sql. Safe to re-run, and a re-run of that file
-- doesn't bring the pack back. Packs already paid for keep their leads, and a UTR
-- already waiting to be checked is still handled on CRM → Lead requests.

begin;

create or replace function public.partner_lead_pack_ended()
returns trigger language plpgsql set search_path = public as $$
begin
  if new.pack = 'paid30' then
    raise exception 'Lead packs have ended. Update the app to see the free leads and Premium.' using errcode = '22023';
  end if;
  return new;
end;
$$;
revoke all on function public.partner_lead_pack_ended() from public, anon, authenticated;

drop trigger if exists partner_lead_pack_ended on public.partner_lead_requests;
create trigger partner_lead_pack_ended before insert on public.partner_lead_requests
  for each row execute function public.partner_lead_pack_ended();

-- Payments started and left unpaid.
update public.partner_lead_requests set status = 'cancelled', updated_at = now()
 where pack = 'paid30' and status = 'awaiting_payment';

commit;
