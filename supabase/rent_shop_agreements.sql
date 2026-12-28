-- ─────────────────────────────────────────────────────────────────────────────
-- Agreements the shop makes itself (vendor.moveazy.co.in → Create New Agreement).
--
-- Run AFTER rent_agreements.sql, partner_schema.sql and number_lock.sql, and
-- again whenever rent_agreements.sql is re-run (this file replaces some of its
-- functions). Safe to re-run.
--
-- Decisions (2026-12-27):
--   * The shop types the details, the page prints them in the shop's own format.
--     Free for the shop; signed on paper; the shop marks it completed.
--   * created → shared → completed. Online requests keep their old path and e-sign.
--   * Each person (tenant, broker, owner) has their own link. It opens without
--     signing in and shows the whole agreement, Aadhaar included: the owner's
--     choice, made knowing a forwarded link can be read. The link is a 128-bit
--     random token, and never carries mobiles or emails.
--   * In the apps, a person matched only by the mobile in their profile (which
--     anyone can type) gets the Aadhaar with its first eight digits hidden. The
--     email they signed in with, or having opened their link, shows it whole.
--   * Editing keeps the link: older versions are kept, e-signatures are cleared.
--   * The list of flats, rents, owners and brokers (with a Google Maps link) is
--     for super admins only; other staff don't see shop-made agreements at all.
-- ─────────────────────────────────────────────────────────────────────────────

begin;

alter table public.rent_agreements
  add column if not exists source     text not null default 'online',
  add column if not exists version    int  not null default 1,
  add column if not exists edited_at  timestamptz,
  add column if not exists shared_at  timestamptz,
  add column if not exists completed_at timestamptz,
  add column if not exists map_url    text not null default '',
  add column if not exists map_pinned boolean not null default false,
  add column if not exists client_key uuid;

alter table public.rent_agreements drop constraint if exists rent_agreements_source_check;
alter table public.rent_agreements add constraint rent_agreements_source_check check (source in ('online','shop'));
alter table public.rent_agreements drop constraint if exists rent_agreements_status_check;
alter table public.rent_agreements add constraint rent_agreements_status_check
  check (status in ('unpaid','with_vendor','ready_to_sign','partially_signed','created','shared','completed','cancelled'));
alter table public.rent_agreements drop constraint if exists rent_agreements_requester_role_check;
alter table public.rent_agreements add constraint rent_agreements_requester_role_check
  check (requester_role in ('owner','broker','tenant','shop'));
-- A second tap on Save (or a retry on a bad network) finds the first one.
create unique index if not exists rent_agreements_client_key_idx on public.rent_agreements (vendor_id, client_key) where client_key is not null;

alter table public.rent_agreement_parties add column if not exists seen_at timestamptz;
alter table public.rent_agreement_parties drop constraint if exists rent_agreement_parties_role_check;
alter table public.rent_agreement_parties add constraint rent_agreement_parties_role_check check (role in ('owner','tenant','broker'));

/* ── Older versions, kept when an agreement people already have is edited ────── */

create table if not exists public.rent_agreement_versions (
  id           uuid primary key default gen_random_uuid(),
  agreement_id uuid not null references public.rent_agreements (id) on delete cascade,
  version      int not null,
  snapshot     jsonb not null,
  saved_at     timestamptz not null default now(),
  saved_by     text not null default '',
  unique (agreement_id, version)
);
alter table public.rent_agreement_versions enable row level security;
revoke all on public.rent_agreement_versions from anon, authenticated;

commit;

-- ─────────────────────────────────────────────────────────────────────────────
-- Helpers
-- ─────────────────────────────────────────────────────────────────────────────

/** A Google Maps search link for an address. */
create or replace function public.rent_map_url(p_address text)
returns text language sql immutable set search_path = public as $$
  select case when trim(coalesce(p_address, '')) = '' then '' else
    'https://www.google.com/maps/search/?api=1&query=' || (
      select string_agg(case when c ~ '^[A-Za-z0-9_.~-]$' then c
                             else regexp_replace(upper(encode(convert_to(c, 'UTF8'), 'hex')), '(..)', '%\1', 'g') end, '' order by i)
        from regexp_split_to_table(trim(p_address), '') with ordinality as t(c, i)) end;
$$;

/** Is this a Google Maps link? */
create or replace function public.rent_is_map_link(p text)
returns boolean language sql immutable as $$
  select coalesce(p, '') ~* '^https://(maps\.app\.goo\.gl/|goo\.gl/maps/|maps\.google\.[a-z.]{2,6}/|(www\.)?google\.[a-z.]{2,6}/maps)' and length(p) <= 2000;
$$;

/** Is the caller this person: 'full' (opened their link, or the email they signed in
    with), 'mobile' (only the mobile in their profile), or null. */
create or replace function public.rent_party_match(pt public.rent_agreement_parties)
returns text language sql stable security definer set search_path = public as $$
  select case
    when auth.uid() is null then null
    when pt.uid = auth.uid() then 'full'
    when pt.email <> '' and lower(pt.email) = lower(coalesce(auth.jwt() ->> 'email', '')) then 'full'
    when pt.mobile <> '' and pt.mobile = public.rent_my_mobile() then 'mobile'
    when pt.role = 'broker' and pt.mobile <> '' and exists (
      select 1 from public.broker_partners b where b.user_id = auth.uid() and public.normalize_mobile(b.phone) = pt.mobile) then 'mobile'
  end;
$$;

/** Everything the printed agreement needs, and nothing else (no mobiles, no emails). */
create or replace function public.rent_doc_json(a public.rent_agreements, p_hide_aadhaar boolean)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', a.id, 'status', a.status, 'version', a.version, 'edited_at', a.edited_at, 'created_at', a.created_at,
    'city', a.city, 'rent', a.rent, 'deposit', a.deposit, 'start_date', a.start_date,
    'duration_months', a.duration_months, 'renewal_date', a.renewal_date, 'details', a.details,
    'tenant_aadhaar', case when a.tenant_aadhaar = '' then ''
                           when p_hide_aadhaar then 'XXXX XXXX ' || right(a.tenant_aadhaar, 4) else a.tenant_aadhaar end,
    'owner_name',  coalesce((select name from public.rent_agreement_parties where agreement_id = a.id and role = 'owner'), ''),
    'tenant_name', coalesce((select name from public.rent_agreement_parties where agreement_id = a.id and role = 'tenant'), ''),
    'shop', coalesce((select name from public.rent_vendors where id = a.vendor_id), ''));
$$;

/** Keep the agreement as it is now, before a change. */
create or replace function public.rent_keep_version(a public.rent_agreements)
returns void language sql security definer set search_path = public as $$
  insert into public.rent_agreement_versions (agreement_id, version, snapshot, saved_by)
  values (a.id, a.version,
          to_jsonb(a) || jsonb_build_object('parties', (select coalesce(jsonb_agg(to_jsonb(p) - 'sign_token'), '[]'::jsonb)
                                                          from public.rent_agreement_parties p where p.agreement_id = a.id)),
          lower(coalesce(auth.jwt() ->> 'email', '')))
  on conflict (agreement_id, version) do nothing;
$$;

/** Parties as JSON (now with when they opened it, for the shop and staff). */
create or replace function public.rent_parties_json(p_id uuid, p_contact boolean, p_token boolean)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'role', role, 'name', name, 'signed', signed, 'signed_at', signed_at,
           'signature_type', signature_type,
           'mobile', case when p_contact then mobile else null end,
           'email',  case when p_contact then email  else null end,
           'seen_at', case when p_contact then seen_at else null end,
           'sign_token', case when p_token then sign_token else null end,
           'sign_url', case when p_token then '/rent/sign/' || sign_token else null end
         ) order by case role when 'owner' then 1 when 'tenant' then 2 else 3 end), '[]'::jsonb)
  from public.rent_agreement_parties where agreement_id = p_id;
$$;

/** One agreement as JSON. p_full = vendor/staff view (contact + Aadhaar). */
create or replace function public.rent_json(a public.rent_agreements, p_full boolean)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'id', a.id, 'city', a.city, 'property_id', a.property_id,
    'requester_role', a.requester_role, 'status', a.status, 'source', a.source,
    'version', a.version, 'edited_at', a.edited_at,
    'price', a.price, 'paid', a.paid, 'paid_at', a.paid_at,
    'rent', a.rent, 'deposit', a.deposit,
    'start_date', a.start_date, 'duration_months', a.duration_months, 'renewal_date', a.renewal_date,
    'details', a.details,
    'tenant_aadhaar', case when p_full then nullif(a.tenant_aadhaar, '') else null end,
    'map_url', case when p_full then a.map_url else null end,
    'map_pinned', a.map_pinned,
    'renewed', a.renewed_to is not null,
    'has_document', (a.document_path <> ''),
    'document_path', case when a.document_path <> '' then a.document_path else null end,
    'document_name', a.document_name, 'document_at', a.document_at,
    'stamped', a.stamped, 'registered', a.registered,
    'vendor', (select jsonb_build_object('id', v.id, 'name', v.name, 'area', v.area,
                        'phone', case when p_full then v.phone else null end)
                 from public.rent_vendors v where v.id = a.vendor_id),
    'parties', public.rent_parties_json(a.id, p_full, false),
    -- a shop's own agreement is renewed by the shop (its Renewals list)
    'renew_due', (a.status = 'completed' and a.source = 'online' and a.renewed_to is null and a.renewal_date is not null
                   and a.renewal_date <= current_date + 30),
    'created_at', a.created_at, 'updated_at', a.updated_at
  );
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- The shop
-- ─────────────────────────────────────────────────────────────────────────────

/** One agreement of the caller's shop, or an error. */
create or replace function public.rent_shop_get(p_id uuid)
returns public.rent_agreements language plpgsql stable security definer set search_path = public as $$
declare a public.rent_agreements;
begin
  select * into a from public.rent_agreements where id = p_id;
  if a.id is null or public.rent_vendor_id() is null or a.vendor_id is distinct from public.rent_vendor_id() or not a.paid then
    raise exception 'Not allowed.';
  end if;
  return a;
end;
$$;

/** The shop's lists. 'requests' online requests to prepare · 'created' made, not shared ·
    'signing' shared or out for e-sign · 'done' · 'renewals' ending within 30 days.
    'pending' / 'in_progress' are the older app's names. */
create or replace function public.rent_vendor_queue(p_status text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v uuid := public.rent_vendor_id();
begin
  if v is null then raise exception 'Not a vendor.'; end if;
  return (
    select coalesce(jsonb_agg(public.rent_json(x, true)
             || jsonb_build_object('parties', public.rent_parties_json(x.id, true, true))
             order by case when p_status = 'renewals' then x.renewal_date end, x.updated_at desc), '[]'::jsonb)
    from (
      select a.* from public.rent_agreements a
       where a.vendor_id = v and a.paid
         and case
               when p_status in ('requests', 'pending')    then a.status = 'with_vendor'
               when p_status = 'created'                   then a.status = 'created'
               when p_status in ('signing', 'in_progress') then a.status in ('shared', 'ready_to_sign', 'partially_signed')
               when p_status = 'done'                      then a.status = 'completed'
               when p_status = 'renewals'                  then a.status = 'completed' and a.renewed_to is null
                                                                and a.renewal_date between current_date - 60 and current_date + 30
               else a.status <> 'cancelled'
             end
       order by a.updated_at desc limit 500) x);
end;
$$;

/** How many in each list. */
create or replace function public.rent_shop_counts()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v uuid := public.rent_vendor_id();
begin
  if v is null then raise exception 'Not a vendor.'; end if;
  return (select jsonb_build_object(
    'requests', count(*) filter (where status = 'with_vendor'),
    'created',  count(*) filter (where status = 'created'),
    'signing',  count(*) filter (where status in ('shared', 'ready_to_sign', 'partially_signed')),
    'done',     count(*) filter (where status = 'completed'),
    'renewals', count(*) filter (where status = 'completed' and renewed_to is null
                                   and renewal_date between current_date - 60 and current_date + 30))
    from public.rent_agreements where vendor_id = v and paid);
end;
$$;

/**
 * Make or edit an agreement. p = { id?, client_key?, renewed_from?, city, rent, deposit,
 * start_date, duration_months, aadhaar, map_link, details,
 * owner / tenant / broker: { name, mobile, email } }.
 * An online request can be corrected here too: when its PDF or signatures
 * exist they are kept as a version and it goes back to be uploaded again.
 */
create or replace function public.rent_shop_save(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v        public.rent_vendors;
  a        public.rent_agreements;
  old      public.rent_agreements;
  pr       public.rent_agreement_parties;
  v_id     uuid := nullif(p ->> 'id', '')::uuid;
  v_key    uuid := nullif(p ->> 'client_key', '')::uuid;
  v_from   uuid := nullif(p ->> 'renewed_from', '')::uuid;
  v_city   text;
  v_rent   int  := nullif(p ->> 'rent', '')::int;
  v_dep    int  := coalesce(nullif(p ->> 'deposit', '')::int, 0);
  v_start  date := nullif(p ->> 'start_date', '')::date;
  v_dur    int  := coalesce(nullif(p ->> 'duration_months', '')::int, 11);
  v_det    jsonb := coalesce(p -> 'details', '{}'::jsonb);
  v_aad    text := regexp_replace(coalesce(p ->> 'aadhaar', ''), '\D', '', 'g');
  v_link   text := trim(coalesce(p ->> 'map_link', ''));
  v_map    text;
  r        text;
  n        text;
  m        text;
  e        text;
  had      boolean;
begin
  select * into v from public.rent_vendors where id = public.rent_vendor_id();
  if v.id is null then raise exception 'Not a vendor.'; end if;

  if trim(coalesce(p -> 'tenant' ->> 'name', '')) = '' then raise exception 'Tenant name is needed.'; end if;
  if trim(coalesce(p -> 'owner' ->> 'name', '')) = '' then raise exception 'Owner name is needed.'; end if;
  if public.normalize_mobile(coalesce(p -> 'tenant' ->> 'mobile', '')) = '' then raise exception 'Enter the tenant''s 10-digit mobile number.'; end if;
  if trim(coalesce(v_det ->> 'address', '')) = '' then raise exception 'The flat''s address is needed.'; end if;
  if coalesce(v_rent, 0) <= 0 then raise exception 'Monthly rent is needed.'; end if;
  if v_dep < 0 then raise exception 'Check the deposit.'; end if;
  if v_start is null then raise exception 'Start date is needed.'; end if;
  if v_dur not between 1 and 120 then raise exception 'Check the number of months.'; end if;
  if v_aad <> '' and length(v_aad) <> 12 then raise exception 'An Aadhaar number has 12 digits.'; end if;
  if v_link <> '' and not public.rent_is_map_link(v_link) then raise exception 'Paste a Google Maps link, or leave it empty.'; end if;
  if jsonb_typeof(v_det) <> 'object' or length(v_det::text) > 20000 then raise exception 'The details are too long.'; end if;
  -- 4-4-4, as printed; a bare 12-digit number could be taken for a phone number
  v_aad := case when v_aad = '' then '' else left(v_aad, 4) || ' ' || substr(v_aad, 5, 4) || ' ' || right(v_aad, 4) end;
  v_city := coalesce(nullif(public.normalize_city(p ->> 'city'), ''), v.city);
  v_map := case when v_link <> '' then v_link else public.rent_map_url((v_det ->> 'address') || ', ' || v_city) end;

  if v_id is null and v_key is not null then
    select * into a from public.rent_agreements where vendor_id = v.id and client_key = v_key;
    if a.id is not null then
      return public.rent_json(a, true) || jsonb_build_object('parties', public.rent_parties_json(a.id, true, true));
    end if;
  end if;

  if v_id is null then
    if v_from is not null then
      select * into old from public.rent_agreements where id = v_from and vendor_id = v.id and status = 'completed' and renewed_to is null;
      v_from := old.id;
    end if;
    insert into public.rent_agreements
      (city, requester_role, vendor_id, status, source, price, paid, paid_at, payment_ref, rent, deposit, start_date,
       duration_months, renewal_date, details, tenant_aadhaar, map_url, map_pinned, client_key, renewed_from)
    values
      (v_city, 'shop', v.id, 'created', 'shop', 0, true, now(), 'shop', v_rent, v_dep, v_start,
       v_dur, (v_start + (v_dur || ' months')::interval)::date, v_det, v_aad, v_map, v_link <> '', v_key, v_from)
    returning * into a;
    if v_from is not null then update public.rent_agreements set renewed_to = a.id where id = v_from; end if;
    perform public.rent_log(a.id, 'shop_created', '{}'::jsonb);
  else
    a := public.rent_shop_get(v_id);
    select * into a from public.rent_agreements where id = v_id for update;
    if a.status = 'cancelled' then raise exception 'This agreement was cancelled.'; end if;
    -- keep what people may already have
    had := a.status not in ('created', 'with_vendor');
    if had then perform public.rent_keep_version(a); end if;
    update public.rent_agreements set
       city = v_city, rent = v_rent, deposit = v_dep, start_date = v_start, duration_months = v_dur,
       renewal_date = (v_start + (v_dur || ' months')::interval)::date,
       details = case when source = 'online' then details || v_det else v_det end,
       tenant_aadhaar = v_aad, map_url = v_map, map_pinned = v_link <> '',
       version = version + (case when had then 1 else 0 end),
       edited_at = case when had then now() else edited_at end,
       -- an online one needs its stamped PDF made again
       status = case when source = 'online' and had then 'with_vendor' else status end,
       document_path = case when source = 'online' and had then '' else document_path end,
       document_name = case when source = 'online' and had then '' else document_name end,
       stamped = case when source = 'online' and had then false else stamped end,
       registered = case when source = 'online' and had then false else registered end
     where id = a.id returning * into a;
    if had then
      update public.rent_agreement_parties
         set signed = false, signed_at = null, signature_type = '', signature_data = '', signed_ip = ''
       where agreement_id = a.id and signed;
    end if;
    perform public.rent_log(a.id, 'shop_edited', jsonb_build_object('version', a.version));
  end if;

  foreach r in array array['owner', 'tenant', 'broker'] loop
    continue when r = 'broker' and a.source = 'online';
    n := left(trim(coalesce(p -> r ->> 'name', '')), 120);
    m := public.normalize_mobile(coalesce(p -> r ->> 'mobile', ''));
    e := left(lower(trim(coalesce(p -> r ->> 'email', ''))), 200);
    if m = '' and trim(coalesce(p -> r ->> 'mobile', '')) <> '' then raise exception 'Check the %''s mobile number.', r; end if;
    if e <> '' and e !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Check the %''s email.', r; end if;
    if r = 'broker' and n = '' and m = '' and e = '' then
      delete from public.rent_agreement_parties where agreement_id = a.id and role = 'broker';
      continue;
    end if;
    select * into pr from public.rent_agreement_parties where agreement_id = a.id and role = r;
    if pr.id is null then
      insert into public.rent_agreement_parties (agreement_id, role, name, mobile, email) values (a.id, r, n, m, e);
    else
      -- a different person: the account linked to the old one is let go
      update public.rent_agreement_parties set name = n, mobile = m, email = e,
             uid = case when pr.mobile = m and pr.email = e then uid end,
             seen_at = case when pr.mobile = m and pr.email = e then seen_at end
       where id = pr.id;
    end if;
  end loop;

  return public.rent_json(a, true) || jsonb_build_object('parties', public.rent_parties_json(a.id, true, true));
end;
$$;

/** The shop's next step for its own agreement: 'share', 'complete' or 'cancel'. */
create or replace function public.rent_shop_step(p_id uuid, p_step text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.rent_agreements := public.rent_shop_get(p_id);
begin
  if a.source <> 'shop' then raise exception 'Online requests finish by e-sign.'; end if;
  if a.status = 'cancelled' then raise exception 'This agreement was cancelled.'; end if;
  if p_step = 'share' then
    update public.rent_agreements set status = 'shared', shared_at = now() where id = a.id and status = 'created';
  elsif p_step = 'complete' then
    update public.rent_agreements set status = 'completed', completed_at = now() where id = a.id and status in ('created', 'shared');
  elsif p_step = 'cancel' then
    if a.status = 'completed' then raise exception 'A completed agreement can be edited, not cancelled.'; end if;
    update public.rent_agreements set status = 'cancelled' where id = a.id;
    update public.rent_agreements set renewed_to = null where id = a.renewed_from and renewed_to = a.id;
  else
    raise exception 'Unknown step.';
  end if;
  perform public.rent_log(a.id, 'shop_' || p_step, '{}'::jsonb);
  select * into a from public.rent_agreements where id = p_id;
  return public.rent_json(a, true) || jsonb_build_object('parties', public.rent_parties_json(a.id, true, true));
end;
$$;

/** The stamped PDF of an online request. A new PDF after somebody signed: the old one
    is kept as a version and both sign again. */
create or replace function public.rent_vendor_upload(p_id uuid, p_path text, p_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.rent_agreements := public.rent_shop_get(p_id); had boolean;
begin
  if a.source <> 'online' then raise exception 'This agreement is made by the app.'; end if;
  if a.status = 'cancelled' then raise exception 'This agreement was cancelled.'; end if;
  if p_path is null or left(p_path, length(a.id::text) + 1) <> (a.id::text || '/') then
    raise exception 'Bad file path.';
  end if;
  had := exists (select 1 from public.rent_agreement_parties where agreement_id = a.id and signed);
  if had then
    perform public.rent_keep_version(a);
    update public.rent_agreement_parties
       set signed = false, signed_at = null, signature_type = '', signature_data = '', signed_ip = ''
     where agreement_id = a.id;
  end if;
  update public.rent_agreements
     set document_path = p_path, document_name = coalesce(p_name, 'agreement.pdf'),
         document_at = now(), document_by = lower(coalesce(auth.jwt() ->> 'email', '')),
         version = version + (case when had then 1 else 0 end),
         edited_at = case when had then now() else edited_at end,
         status = 'ready_to_sign'
   where id = p_id;
  perform public.rent_log(p_id, 'document_uploaded', jsonb_build_object('name', p_name));
  select * into a from public.rent_agreements where id = p_id;
  return public.rent_json(a, true) || jsonb_build_object('parties', public.rent_parties_json(a.id, true, true));
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- The people on it
-- ─────────────────────────────────────────────────────────────────────────────

/** /agreement/<token>: the whole agreement for whoever holds the link, signed in or not. */
create or replace function public.rent_shared(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pt public.rent_agreement_parties; a public.rent_agreements;
begin
  if coalesce(p_token, '') !~ '^[0-9a-f]{32}$' then raise exception 'This link is not valid.'; end if;
  select * into pt from public.rent_agreement_parties where sign_token = p_token;
  if pt.id is null then raise exception 'This link is not valid.'; end if;
  select * into a from public.rent_agreements where id = pt.agreement_id;
  if a.source <> 'shop' then raise exception 'This link is not valid.'; end if;
  if a.status = 'cancelled' then raise exception 'The shop has withdrawn this agreement.'; end if;
  update public.rent_agreement_parties set seen_at = now() where id = pt.id and seen_at is null;
  return public.rent_doc_json(a, false) || jsonb_build_object('role', pt.role, 'name', pt.name);
end;
$$;

/** Signed in with the link in hand: put the agreement in this person's app. The first
    account wins; the shop's and staff accounts are never tied to it. */
create or replace function public.rent_share_claim(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pt public.rent_agreement_parties; a public.rent_agreements;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into pt from public.rent_agreement_parties where sign_token = p_token;
  select * into a from public.rent_agreements where id = pt.agreement_id;
  if a.id is null or a.source <> 'shop' or a.status = 'cancelled' then raise exception 'This link is not valid.'; end if;
  if pt.uid is null and not public.rent_is_vendor() and not public.is_crm_staff() then
    update public.rent_agreement_parties set uid = auth.uid() where id = pt.id and uid is null;
  end if;
  return jsonb_build_object('id', a.id, 'role', pt.role);
end;
$$;

/** The printed agreement inside the person's own app. */
create or replace function public.rent_my_document(p_id uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.rent_agreements; pt public.rent_agreement_parties; how text;
begin
  select * into a from public.rent_agreements where id = p_id;
  if a.id is null or a.source <> 'shop' or a.status = 'cancelled' then raise exception 'Not found.'; end if;
  select x.* into pt from public.rent_agreement_parties x
   where x.agreement_id = a.id and public.rent_party_match(x) is not null
   order by (public.rent_party_match(x) = 'full') desc limit 1;
  if pt.id is null then raise exception 'Not allowed.'; end if;
  how := public.rent_party_match(pt);
  update public.rent_agreement_parties set seen_at = now() where id = pt.id and seen_at is null;
  return public.rent_doc_json(a, how <> 'full') || jsonb_build_object('role', pt.role, 'name', pt.name);
end;
$$;

/** Agreements a shop made that this person hasn't opened yet (their app's home card). */
create or replace function public.rent_my_new()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'role', x.role, 'address', x.address, 'rent', x.rent, 'shop', x.shop)
                            order by x.created_at desc), '[]'::jsonb)
  from (
    select a.id, p.role, a.details ->> 'address' as address, a.rent, a.created_at,
           (select name from public.rent_vendors v where v.id = a.vendor_id) as shop
      from public.rent_agreement_parties p join public.rent_agreements a on a.id = p.agreement_id
     where auth.uid() is not null and p.seen_at is null and a.source = 'shop' and a.status <> 'cancelled'
       and (p.uid = auth.uid()
            or (p.email <> '' and lower(p.email) = lower(coalesce(auth.jwt() ->> 'email', '')))
            or (p.mobile <> '' and p.mobile in (public.rent_my_mobile(),
                  (select public.normalize_mobile(b.phone) from public.broker_partners b where b.user_id = auth.uid() and p.role = 'broker'))))
     order by a.created_at desc limit 5) x;
$$;

/** Agreements the caller is on. Shop-made ones carry no sign link. */
create or replace function public.rent_my_agreements()
returns jsonb language sql stable security definer set search_path = public as $$
  with mine as (
    select a.* from public.rent_agreements a
     where (a.requester_uid = auth.uid()
        or exists (select 1 from public.rent_agreement_parties p where p.agreement_id = a.id and public.rent_party_match(p) is not null
                     and (p.uid = auth.uid() or lower(p.email) = lower(coalesce(auth.jwt() ->> 'email', '')) or p.mobile <> '')))
       and not (a.source = 'shop' and a.status = 'cancelled')
       and auth.uid() is not null
       and a.id in (
         select id from public.rent_agreements where requester_uid = auth.uid()
         union select agreement_id from public.rent_agreement_parties where uid = auth.uid()
         union select agreement_id from public.rent_agreement_parties where email <> '' and lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
         union select agreement_id from public.rent_agreement_parties where mobile <> '' and mobile = public.rent_my_mobile()
         union select agreement_id from public.rent_agreement_parties where role = 'broker' and mobile <> ''
                 and mobile = (select public.normalize_mobile(b.phone) from public.broker_partners b where b.user_id = auth.uid()))
  )
  select coalesce(jsonb_agg(
    public.rent_json(mine, false) ||
    jsonb_build_object(
      'my_party', (select to_jsonb(x) from (
         select pp.role, pp.signed, pp.seen_at is null as is_new,
                case when pp.signed or mine.source = 'shop' then null else pp.sign_token end as sign_token,
                case when pp.signed or mine.source = 'shop' then null else '/rent/sign/' || pp.sign_token end as sign_url
         from public.rent_agreement_parties pp
         where pp.agreement_id = mine.id and public.rent_party_match(pp) is not null
         order by (public.rent_party_match(pp) = 'full') desc
         limit 1) x)
    ) order by mine.created_at desc), '[]'::jsonb)
  from mine;
$$;

/** One agreement. Shop-made ones answer super admins and their shop only; the
    people on it read it with rent_my_document. */
create or replace function public.rent_agreement(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare a public.rent_agreements; v_staff boolean; v_shop boolean;
begin
  select * into a from public.rent_agreements where id = p_id;
  if a.id is null then raise exception 'Not found.'; end if;
  v_staff := case when a.source = 'shop' then public.is_super_admin() else public.is_crm_staff() end;
  v_shop := a.vendor_id is not null and a.vendor_id = public.rent_vendor_id() and a.paid;
  if not coalesce(a.requester_uid = auth.uid() or v_staff or v_shop
          or (a.source = 'online' and exists (select 1 from public.rent_agreement_parties p where p.agreement_id = a.id
                      and public.rent_party_match(p) is not null)), false) then
    raise exception 'Not allowed.';
  end if;
  return public.rent_json(a, coalesce(v_staff or (a.vendor_id is not null and a.vendor_id = public.rent_vendor_id()), false));
end;
$$;

/** Open a sign link (online requests only). */
create or replace function public.rent_sign_view(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pt public.rent_agreement_parties; a public.rent_agreements;
begin
  if auth.uid() is null then raise exception 'Sign in to view this agreement.'; end if;
  select * into pt from public.rent_agreement_parties where sign_token = p_token;
  if pt.id is null then raise exception 'This link is not valid.'; end if;
  select * into a from public.rent_agreements where id = pt.agreement_id;
  if a.source <> 'online' then raise exception 'This link is not valid.'; end if;
  if pt.uid is null then
    update public.rent_agreement_parties set uid = auth.uid() where id = pt.id and uid is null;
  end if;
  return public.rent_json(a, false)
    || jsonb_build_object('my_party', jsonb_build_object(
         'role', pt.role, 'name', pt.name, 'signed', pt.signed,
         'sign_token', case when pt.signed then null else pt.sign_token end));
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- CRM: other staff keep seeing online requests only
-- ─────────────────────────────────────────────────────────────────────────────

create or replace function public.crm_rent_list(p_city text default null, p_status text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_crm_staff() then raise exception 'Not allowed.'; end if;
  return (
    select coalesce(jsonb_agg(public.rent_json(a, true)
             || jsonb_build_object('parties', public.rent_parties_json(a.id, true, false))
             order by a.created_at desc), '[]'::jsonb)
    from public.rent_agreements a
    where a.source = 'online' and public.crm_city_ok(a.city)
      and (p_city is null or p_city = '' or lower(p_city) = 'all' or a.city = public.normalize_city(p_city))
      and (p_status is null or p_status = '' or a.status = p_status));
end;
$$;

create or replace function public.crm_rent_renewals(p_city text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_crm_staff() then raise exception 'Not allowed.'; end if;
  return (
    select coalesce(jsonb_agg(public.rent_json(a, true)
             || jsonb_build_object('parties', public.rent_parties_json(a.id, true, false))
             order by a.renewal_date), '[]'::jsonb)
    from public.rent_agreements a
    where a.source = 'online' and a.status = 'completed' and a.renewed_to is null and a.renewal_date is not null
      and a.renewal_date <= current_date + 45
      and public.crm_city_ok(a.city)
      and (p_city is null or p_city = '' or lower(p_city) = 'all' or a.city = public.normalize_city(p_city)));
end;
$$;

create or replace function public.crm_rent_detail(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare a public.rent_agreements;
begin
  if not public.is_crm_staff() then raise exception 'Not allowed.'; end if;
  select * into a from public.rent_agreements where id = p_id;
  if a.id is null or not public.crm_city_ok(a.city) or (a.source = 'shop' and not public.is_super_admin()) then raise exception 'Not found.'; end if;
  return public.rent_json(a, true)
    || jsonb_build_object('parties', public.rent_parties_json(a.id, true, true))
    || jsonb_build_object('events', (select coalesce(jsonb_agg(jsonb_build_object(
          'kind', e.kind, 'actor', e.actor, 'meta', e.meta, 'at', e.created_at) order by e.created_at), '[]'::jsonb)
        from public.rent_agreement_events e where e.agreement_id = a.id));
end;
$$;

create or replace function public.crm_rent_assign_vendor(p_id uuid, p_vendor uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a public.rent_agreements;
begin
  if not (public.is_super_admin() or public.has_admin_scope('partners.manage')) then raise exception 'Not allowed.'; end if;
  select * into a from public.rent_agreements where id = p_id;
  if a.id is null or a.source = 'shop' or not public.crm_city_ok(a.city) then raise exception 'Not found.'; end if;
  update public.rent_agreements set vendor_id = p_vendor where id = p_id;
  perform public.rent_log(p_id, 'vendor_assigned', jsonb_build_object('vendor', p_vendor));
  select * into a from public.rent_agreements where id = p_id;
  return public.rent_json(a, true);
end;
$$;

/** Super admin: every flat the shops wrote an agreement for, newest first. A renewed
    agreement is replaced by its renewal, so a flat isn't listed twice. */
create or replace function public.crm_rent_flats(p_city text default null, p_q text default null, p_limit int default 50, p_offset int default 0)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare s text := lower(trim(coalesce(p_q, '')));
begin
  if not public.is_super_admin() then raise exception 'Not allowed.'; end if;
  return (
    with hit as (
      select a.* from public.rent_agreements a
       where a.source = 'shop' and a.status <> 'cancelled' and a.renewed_to is null
         and (coalesce(p_city, '') = '' or lower(p_city) = 'all' or a.city = public.normalize_city(p_city))
         and (s = '' or position(s in lower(a.city || ' ' || coalesce(a.details ->> 'address', '') || ' ' || coalesce(a.details ->> 'flat_type', ''))) > 0
              or exists (select 1 from public.rent_agreement_parties p where p.agreement_id = a.id
                           and position(s in lower(p.name || ' ' || p.mobile || ' ' || p.email)) > 0))),
    page as (select * from hit order by created_at desc limit least(greatest(coalesce(p_limit, 50), 1), 200) offset greatest(coalesce(p_offset, 0), 0))
    select jsonb_build_object(
      'total', (select count(*) from hit),
      'rows', coalesce((select jsonb_agg(jsonb_build_object(
          'id', a.id, 'city', a.city, 'address', a.details ->> 'address', 'area', a.details ->> 'area', 'flat_type', a.details ->> 'flat_type',
          'rent', a.rent, 'deposit', a.deposit, 'start_date', a.start_date, 'renewal_date', a.renewal_date,
          'map_url', a.map_url, 'map_pinned', a.map_pinned, 'status', a.status, 'version', a.version, 'created_at', a.created_at,
          'shop', (select v.name from public.rent_vendors v where v.id = a.vendor_id),
          'parties', public.rent_parties_json(a.id, true, false)) order by a.created_at desc) from page a), '[]'::jsonb)));
end;
$$;

/** Super admin: the older versions of one agreement, newest first. */
create or replace function public.crm_rent_versions(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_super_admin() then raise exception 'Not allowed.'; end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('version', version, 'saved_at', saved_at, 'saved_by', saved_by, 'snapshot', snapshot)
                                    order by version desc), '[]'::jsonb)
            from public.rent_agreement_versions where agreement_id = p_id);
end;
$$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Number lock: a shop may call or WhatsApp the people on the agreements it made
-- ─────────────────────────────────────────────────────────────────────────────

do $$
declare f record; d text;
  old_rule constant text := 'a.status in (''with_vendor'', ''ready_to_sign'', ''partially_signed'')';
  new_rule constant text := '(a.status in (''with_vendor'', ''ready_to_sign'', ''partially_signed'') or (a.source = ''shop'' and a.status <> ''cancelled''))';
begin
  for f in select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname like 'pn\_%' and position(old_rule in p.prosrc) > 0
              and position(new_rule in p.prosrc) = 0 loop
    d := replace(pg_get_functiondef(f.oid), old_rule, new_rule);
    execute d;
  end loop;
end $$;

-- ─────────────────────────────────────────────────────────────────────────────
-- Grants
-- ─────────────────────────────────────────────────────────────────────────────

do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname in (
              'rent_map_url','rent_is_map_link','rent_party_match','rent_doc_json','rent_keep_version','rent_parties_json','rent_json',
              'rent_shop_get','rent_vendor_queue','rent_shop_counts','rent_shop_save','rent_shop_step','rent_vendor_upload','rent_vendor_update',
              'rent_shared','rent_share_claim','rent_my_document','rent_my_new','rent_my_agreements','rent_agreement','rent_sign_view',
              'crm_rent_list','crm_rent_renewals','crm_rent_detail','crm_rent_assign_vendor','crm_rent_flats','crm_rent_versions') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    -- rent_vendor_update (edits without keeping a version) is replaced by rent_shop_save
    if f.proname in ('rent_vendor_queue','rent_shop_counts','rent_shop_save','rent_shop_step','rent_vendor_upload','rent_shared','rent_share_claim',
                     'rent_my_document','rent_my_new','rent_my_agreements','rent_agreement','rent_sign_view','crm_rent_list','crm_rent_renewals',
                     'crm_rent_detail','crm_rent_assign_vendor','crm_rent_flats','crm_rent_versions') then
      execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $$;
grant execute on function public.rent_shared(text) to anon;
notify pgrst, 'reload schema';
