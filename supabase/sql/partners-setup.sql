-- Kitchen Circuit: "Looking for a partner" list on the registration page.
-- Signed-in players can list themselves for a doubles division, see who else is looking (name, rating, note only),
-- and tap "Team up", which registers the team and sends the other player an invite without showing anyone's email.
-- Run once in Supabase > SQL Editor, after the earlier scripts. Safe to run again.

create table if not exists public.lfp (
  id uuid primary key default gen_random_uuid(),
  event_id text not null references public.events(id) on delete cascade,
  division text not null,
  player uuid not null references public.players(id) on delete cascade,
  note text not null default '',
  created_at timestamptz not null default now(),
  unique (event_id, division, player)
);
alter table public.lfp enable row level security;
-- no direct table access; everything goes through the functions below
revoke all on public.lfp from anon, authenticated;

-- who's looking in an event (hides anyone already on a team in that division)
create or replace function public.lfp_list(p_event text)
returns table (id uuid, division text, name text, rating numeric, singles numeric, nr_d boolean, self_d numeric, note text, mine boolean, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select l.id, l.division, p.name, p.dupr_rating, p.dupr_singles, p.nr_d, p.self_d, l.note, l.player = auth.uid(), l.created_at
  from lfp l join players p on p.id = l.player
  where l.event_id = p_event and auth.uid() is not null
    and not public.reg_taken(l.event_id, l.division, l.player, coalesce(p.email, ''))
  order by l.division, l.created_at;
$$;
revoke all on function public.lfp_list(text) from public;
grant execute on function public.lfp_list(text) to authenticated;

-- add or update my listing
create or replace function public.lfp_add(p_event text, p_div text, p_note text) returns void
language plpgsql security definer set search_path = public as $$
declare ev events; dv jsonb; me players;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into me from players where id = auth.uid();
  if me.id is null or me.name = '' or me.dupr_id = '' then raise exception 'Finish your profile first (name and DUPR ID).'; end if;
  select * into ev from events where id = p_event;
  if ev.id is null or ev.status <> 'open' then raise exception 'Registration for this event is not open.'; end if;
  select d into dv from jsonb_array_elements(ev.divisions) d where d ->> 'key' = p_div;
  if dv is null then raise exception 'That division is not part of this event.'; end if;
  if coalesce(dv ->> 'name', '') ~* 'singles' then raise exception 'Singles divisions don''t need a partner.'; end if;
  if reg_taken(p_event, p_div, me.id, me.email) then raise exception 'You''re already on a team in this division.'; end if;
  insert into lfp (event_id, division, player, note) values (p_event, p_div, me.id, left(trim(coalesce(p_note, '')), 120))
  on conflict (event_id, division, player) do update set note = excluded.note;
end $$;
revoke all on function public.lfp_add(text, text, text) from public;
grant execute on function public.lfp_add(text, text, text) to authenticated;

create or replace function public.lfp_remove(p_id uuid) returns void
language sql security definer set search_path = public as $$
  delete from lfp where id = p_id and player = auth.uid();
$$;
revoke all on function public.lfp_remove(uuid) from public;
grant execute on function public.lfp_remove(uuid) to authenticated;

-- "Team up": register a team with the listed player as my partner; they get an invite to accept
create or replace function public.lfp_team(p_id uuid, p_team_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare l lfp; them players; new_id uuid;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into l from lfp where id = p_id;
  if l.id is null then raise exception 'That player is no longer looking for a partner.'; end if;
  if l.player = auth.uid() then raise exception 'That''s your own listing.'; end if;
  select * into them from players where id = l.player;
  new_id := public.register_team(l.event_id, l.division, them.email, them.name, p_team_name);
  delete from lfp where event_id = l.event_id and division = l.division and player in (l.player, auth.uid());
  return new_id;
end $$;
revoke all on function public.lfp_team(uuid, text) from public;
grant execute on function public.lfp_team(uuid, text) to authenticated;
