-- "Request a flat" on the gated societies site (moveazy.co.in/gated-society-bangalore-01).
--
-- One call saves the whole request, so a visitor who never presses send in WhatsApp is still a lead:
--   save_lead_intake  finds or makes the client by mobile number (source gated_societies);
--   society_enquire   adds the Society lead, the activity, the team's alert and, for a society a partner
--                     has live, the partner's alert. One lead per person per society a day.
-- Here we add what they picked (size, budget, move-in) to the lead, the activity and the requirement card.
-- What the team or the client already saved is never overwritten.
--
-- Run after society_public.sql, society_cities.sql, lead_intake_direct.sql and lead_types.sql. Safe to run again.

begin;

create or replace function public.society_site_request(
  p_code       text,
  p_name       text,
  p_phone      text,
  p_bhk        text,
  p_budget_min int default null,
  p_budget_max int default null,
  p_move_in    text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  ph   text := public.normalize_mobile(p_phone);
  nm   text := left(btrim(coalesce(p_name, '')), 60);
  mi   text := btrim(coalesce(p_move_in, ''));
  s    public.society_prospects;
  k    text;
  cid  uuid;
  lid  uuid;
  said text;
begin
  if coalesce(ph, '') !~ '^[6-9][0-9]{9}$' then raise exception 'Enter a 10-digit mobile number.' using errcode = '22023'; end if;
  if nm = '' then raise exception 'Add your name.' using errcode = '22023'; end if;
  if coalesce(p_bhk, '') !~ '^[1-4] BHK$' then raise exception 'Pick a size.' using errcode = '22023'; end if;
  if mi not in ('Immediately', 'Within 15 days', 'Within 1 month', 'Flexible') then raise exception 'Pick when you want to move in.' using errcode = '22023'; end if;
  if p_budget_min not between 0 and 1000000 or p_budget_max not between 1 and 1000000 or p_budget_min > p_budget_max then
    raise exception 'Pick a budget.' using errcode = '22023';
  end if;
  select * into s from public.society_prospects where public_code = upper(btrim(p_code));
  if s.id is null or not public.sp_listed(s) then raise exception 'This society isn''t listed right now.' using errcode = '22023'; end if;

  -- Two taps at once must not make two clients.
  perform pg_advisory_xact_lock(hashtext('society_site_request:' || ph));

  -- One number asking about many societies a day is not a tenant: stop alerting the team.
  if (select count(*) from public.society_leads l where l.phone = ph and l.created_at > now() - interval '1 day') >= 10 then
    return jsonb_build_object('ok', true);
  end if;

  select l.lead_key into k from public.lead_intake l
   where l.phone = ph and l.utm ->> 'source' = 'gated_societies' order by l.updated_at desc limit 1;
  k := coalesce(k, replace(gen_random_uuid()::text, '-', ''));
  perform public.save_lead_intake(
    p_lead_key => k, p_name => nm, p_phone => ph, p_utm => jsonb_build_object('source', 'gated_societies'),
    p_prefs => jsonb_strip_nulls(jsonb_build_object('city', s.city, 'society', s.name, 'flatTypes', jsonb_build_array(p_bhk),
                                                    'budgetMin', p_budget_min, 'budgetMax', p_budget_max, 'moveInDate', mi)));
  perform public.society_enquire(s.public_code, k);

  select crm_client_id into cid from public.lead_intake where lead_key = k;
  said := concat_ws(' · ', p_bhk,
            case when p_budget_max is null and p_budget_min is null then null
                 when p_budget_max is null then format('above ₹%sK', p_budget_min / 1000)
                 when coalesce(p_budget_min, 0) = 0 then format('up to ₹%sK', p_budget_max / 1000)
                 else format('₹%sK–%sK', p_budget_min / 1000, p_budget_max / 1000) end,
            'move in: ' || lower(mi));

  select id into lid from public.society_leads where prospect_id = s.id and client_id = cid order by created_at desc limit 1;
  if not exists (select 1 from public.society_lead_events where lead_id = lid and body = said and at > now() - interval '1 day') then
    insert into public.society_lead_events (lead_id, actor, kind, body) values (lid, nm, 'Wants', said);
    insert into public.crm_activities (client_id, type, body)
    values (cid, 'partner', format('Societies site: wants %s in %s', said, s.name));
  end if;

  -- The requirement card, only while nobody has filled one: neither the team nor the client's own account.
  if not exists (select 1 from public.crm_clients c join public.user_requirements r on r.user_id = c.user_id where c.id = cid) then
    insert into public.crm_client_requirements (client_id, flat_types, budget_min, budget_max, move_in, updated_by)
    values (cid, array[p_bhk], nullif(p_budget_min, 0), p_budget_max, mi, 'societies site')
    on conflict (client_id) do nothing;
  end if;

  return jsonb_build_object('ok', true);
end;
$$;

revoke all on function public.society_site_request(text, text, text, text, int, int, text) from public;
grant execute on function public.society_site_request(text, text, text, text, int, int, text) to anon, authenticated;

commit;
