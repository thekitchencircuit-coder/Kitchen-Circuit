-- Kitchen Circuit league: a "league scorer" login that can enter league scores and subs only.
-- Paste into Supabase > SQL Editor and Run. It adds a list and two rules; nothing existing is changed.

create table if not exists public.league_scorers (email text primary key);
alter table public.league_scorers enable row level security;   -- no rules = nobody can read or change it from the site

create or replace function public.is_league() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from league_scorers where email = lower(coalesce(auth.jwt() ->> 'email', '')));
$$;
grant execute on function public.is_league() to anon, authenticated;

-- league scorers may write the weekly league score sheets (league/w1 ... league/w7) and nothing else
drop policy if exists "league scorers insert" on public.docs;
create policy "league scorers insert" on public.docs for insert to authenticated
  with check (public.is_league() and path like 'league/w%');
drop policy if exists "league scorers update" on public.docs;
create policy "league scorers update" on public.docs for update to authenticated
  using (public.is_league() and path like 'league/w%') with check (public.is_league() and path like 'league/w%');

-- the shared league login (create this user first under Authentication > Users > Add user)
insert into public.league_scorers (email) values ('league@tkc.com') on conflict do nothing;

select email as league_scorer_logins from public.league_scorers;
