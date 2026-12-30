-- ════════════════════════════════════════════════════════════════════════════
-- Priority closures: contact numbers shown to named people (2026-12-30).
--
-- The number lock (number_lock.sql) hides every number from everyone but the
-- owner's two accounts. The people in pn_sheet_viewers also see the clients'
-- full numbers, on the Priority closures sheet only: crm_sheet_numbers() is the
-- one answer api/gate passes on unswapped, and it is empty for anybody else.
-- Everywhere else in the CRM they stay under the lock like the rest.
--
-- It runs with the caller's own row rules, so it never answers with a client
-- they can't open (their cities, their clients), and only with clients on the
-- sheet.
--
-- To take it back: delete from public.pn_sheet_viewers where email = '...';
-- Idempotent. Run after number_lock.sql and crm_priority_sheet.sql.
-- ════════════════════════════════════════════════════════════════════════════

begin;

create table if not exists public.pn_sheet_viewers (
  email    text primary key check (email = lower(email)),
  added_at timestamptz not null default now()
);
alter table public.pn_sheet_viewers enable row level security;
revoke all on public.pn_sheet_viewers from public, anon, authenticated;

insert into public.pn_sheet_viewers (email) values ('amansolanki262@gmail.com') on conflict (email) do nothing;

/** May I see the numbers on the sheet? On the list, and still on the CRM team. */
create or replace function public.pn_sheet_viewer()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.pn_is_staff() and exists (select 1 from public.pn_sheet_viewers v where v.email = public.pn_me());
$$;

/** { client id: phone } for the sheet's clients I can open; null when I'm not on the list. */
create or replace function public.crm_sheet_numbers()
returns jsonb
language sql
stable
security invoker
set search_path = public
as $$
  select case when public.pn_sheet_viewer() then
    coalesce((select jsonb_object_agg(c.id, c.phone)
                from public.crm_clients c
                join public.crm_priority_clients p on p.client_id = c.id
               where coalesce(c.phone, '') <> ''), '{}'::jsonb)
  end;
$$;

revoke all on function public.pn_sheet_viewer() from public, anon;
revoke all on function public.crm_sheet_numbers() from public, anon;
grant execute on function public.pn_sheet_viewer() to authenticated;
grant execute on function public.crm_sheet_numbers() to authenticated;

commit;

notify pgrst, 'reload schema';
