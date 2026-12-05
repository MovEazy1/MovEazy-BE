-- ─────────────────────────────────────────────────────────────────────────────
-- Rental guide: "pick your top 3" (2026-12-05).
--
-- The guide now asks for a top 3 (order = weight) instead of 19 levels. The
-- same top 3 in a new order keeps the same levels but makes a new preset, so
-- guide_profile_save treats a new preset as new answers too (history
-- "preset", weights start again from it) and checks the preset adds up to 100.
--
-- Only this function changes; rental_guide_areas.sql carries the same text.
-- Re-runnable. Grants are kept by create or replace.
-- ─────────────────────────────────────────────────────────────────────────────
begin;

create or replace function public.guide_profile_save(p_lead_key text, p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  g      public.guide_profiles;
  k      text;
  lv     jsonb;
  wt     jsonb;
  pre    jsonb;
  newpre jsonb;
  newwt  jsonb;
  hist   jsonb := '[]'::jsonb;
  total  int := 0;
begin
  if coalesce(p_lead_key, '') !~ '^[0-9a-f]{32}$' then raise exception 'invalid lead key' using errcode = '22023'; end if;
  if p is null or jsonb_typeof(p) <> 'object' or pg_column_size(p) > 30000 then raise exception 'Nothing to save.' using errcode = '22023'; end if;
  lv := case when jsonb_typeof(p -> 'levels') = 'object' then p -> 'levels' end;
  wt := case when jsonb_typeof(p -> 'weights') = 'object' then p -> 'weights' end;
  if lv is not null then
    for k in select jsonb_object_keys(lv) loop
      if not (k = any(public.guide_factor_keys())) or coalesce(lv ->> k, '') !~ '^[0-3]$' then raise exception 'Bad level for %', k using errcode = '22023'; end if;
    end loop;
  end if;
  if wt is not null then
    for k in select jsonb_object_keys(wt) loop
      if not (k = any(public.guide_factor_keys())) or jsonb_typeof(wt -> k) <> 'number' or (wt ->> k)::numeric not between 0 and 100 then
        raise exception 'Bad weight for %', k using errcode = '22023';
      end if;
      total := total + (wt ->> k)::int;
    end loop;
    if total <> 100 then raise exception 'Weights must add up to 100.' using errcode = '22023'; end if;
  end if;
  pre := case when jsonb_typeof(p -> 'preset') = 'object' and p -> 'preset' <> '{}'::jsonb then p -> 'preset' end;
  if pre is not null then
    total := 0;
    for k in select jsonb_object_keys(pre) loop
      if not (k = any(public.guide_factor_keys())) or jsonb_typeof(pre -> k) <> 'number' or (pre ->> k)::numeric not between 0 and 100 then
        raise exception 'Bad preset for %', k using errcode = '22023';
      end if;
      total := total + (pre ->> k)::int;
    end loop;
    if total <> 100 then raise exception 'The preset must add up to 100.' using errcode = '22023'; end if;
  end if;

  select * into g from public.guide_profiles where lead_key = p_lead_key for update;
  if g.id is null then
    insert into public.guide_profiles (lead_key, user_id, source) values (p_lead_key, auth.uid(), 'guide') returning * into g;
  end if;
  newpre := g.preset;
  newwt := g.weights;
  if (lv is not null and lv is distinct from g.levels) or (pre is not null and pre is distinct from g.preset) then
    -- New answers (new levels, or a new preset — the same top 3 in a new order keeps the levels):
    -- a new preset, and the weights start again from it.
    newpre := coalesce(pre, wt, g.preset);
    newwt := coalesce(wt, newpre);
    hist := jsonb_build_array(jsonb_build_object('at', now(), 'kind', 'preset'));
  elsif wt is not null and wt is distinct from g.weights then
    newwt := wt;
    if g.preset = '{}'::jsonb then newpre := wt; end if;
    if g.weights <> '{}'::jsonb then hist := jsonb_build_array(jsonb_build_object('at', now(), 'kind', 'edited')); end if;
  end if;
  update public.guide_profiles set
    city     = coalesce(public.normalize_city(nullif(p ->> 'city', '')), city),
    user_id  = coalesce(user_id, auth.uid()),
    source   = 'guide',
    levels   = coalesce(lv, levels),
    preset   = newpre,
    weights  = newwt,
    plan     = case when jsonb_typeof(p -> 'plan') = 'object' then p -> 'plan' else plan end,
    results  = case when jsonb_typeof(p -> 'results') = 'array' then p -> 'results' else results end,
    history  = case when hist = '[]'::jsonb then history else (select coalesce(jsonb_agg(h), '[]'::jsonb) from (
                 select h from jsonb_array_elements(hist || history) with ordinality e(h, n) order by n limit 60) t) end,
    updated_at = now()
  where id = g.id;
  return public.guide_profile_get(p_lead_key);
end;
$$;

commit;
