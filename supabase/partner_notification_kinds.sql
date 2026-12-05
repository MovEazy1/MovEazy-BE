-- Partner notifications: allow every kind the code actually sends.
--
-- partner_notifications.kind is checked against a list, and each feature that
-- added a new kind was meant to widen it. Three never did, so their inserts
-- were refused (check violation 23514) and the whole calling function failed:
--   follow_ups    crm_follow_ups.sql / lead_types.sql — the partner's daily
--                 "N MovEazy clients to follow up today" (follow_up_digest_poke
--                 400'd on every CRM and partner-app open)
--   lead_removed  crm_follow_ups.sql — the CRM taking a lead off a partner
--   listing_live  whatsapp_intake.sql — approving a WhatsApp flat for a partner
--
-- Keeps every kind already allowed or already stored, adds the missing ones.
-- Safe to re-run. Run it after every other file that rewrites this check.

do $$
declare
  d    text;
  vals text[];
begin
  select pg_get_constraintdef(oid) into d from pg_constraint where conname = 'partner_notifications_kind_check';
  if d is null then return; end if;               -- no check at all: nothing is refused
  vals := array(
    select w from (
      select (regexp_matches(d, '[a-z][a-z_]*', 'g'))[1] as w
      union select kind from public.partner_notifications
      union select unnest(array['follow_ups', 'lead_removed', 'listing_live'])
    ) x
    where w is not null and w not in ('kind', 'any', 'array', 'text', 'check')
    order by w);
  alter table public.partner_notifications drop constraint partner_notifications_kind_check;
  execute format('alter table public.partner_notifications add constraint partner_notifications_kind_check check (kind = any (%L::text[]))', vals);
end $$;
