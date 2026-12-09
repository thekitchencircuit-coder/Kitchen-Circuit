-- Kitchen Circuit league: players sign in with Google, enter the scores of their own games,
-- and someone on the other side confirms them. Only confirmed scores count.
-- Paste into Supabase > SQL Editor and Run. Adds two functions; nothing existing is changed.
-- Player emails are kept in private/league (scorekeepers only), aligned with the player list in league/setup.

-- which player slot (0-7) the signed-in email is, or null
create or replace function public.league_me(p_ns text default '') returns int
language plpgsql stable security definer set search_path = public as $$
declare em text := lower(coalesce(auth.jwt() ->> 'email', '')); arr jsonb; i int;
begin
  if p_ns not in ('', 't/') or em = '' then return null; end if;
  select data -> 'emails' into arr from private_docs where path = p_ns || 'private/league';
  if arr is null then return null; end if;
  for i in 0 .. jsonb_array_length(arr) - 1 loop
    if lower(trim(arr ->> i)) = em then return i; end if;
  end loop;
  return null;
end $$;

-- the players in one game, using the same rotation as league.html (8 players, 7 weeks)
create or replace function public.league_game_players(p_week int, p_game text) returns int[]
language plpgsql immutable as $$
declare r int; pr int[]; teams int[][]; skip int[] := array[2,1,0,1,2,0,0];
  mu int[][][] := array[[[0,1],[2,3]],[[0,2],[1,3]],[[0,3],[1,2]]]; use int[] := '{}'; k int; ri int; ci int; m int; si int; ta int; tb int;
begin
  if p_week < 0 or p_week > 6 then return null; end if;
  if p_game ~ '^d[01][01]$' then
    r := p_week;
    teams := array[[7, r], [(r+1)%7, (r+6)%7], [(r+2)%7, (r+5)%7], [(r+3)%7, (r+4)%7]];
    for k in 0..2 loop if k <> skip[p_week+1] then use := use || k; end if; end loop;
    ri := substr(p_game,2,1)::int; ci := substr(p_game,3,1)::int; m := use[ri+1];
    ta := mu[m+1][ci+1][1]; tb := mu[m+1][ci+1][2];
    return array[teams[ta+1][1], teams[ta+1][2], teams[tb+1][1], teams[tb+1][2]];
  elsif p_game ~ '^s[0-3]$' then
    r := (p_week + 3) % 7; si := substr(p_game,2,1)::int;
    teams := array[[7, r], [(r+1)%7, (r+6)%7], [(r+2)%7, (r+5)%7], [(r+3)%7, (r+4)%7]];
    return array[teams[si+1][1], teams[si+1][2]];
  end if;
  return null;
end $$;

-- a player enters the score of a game they are in. It stays "waiting" until someone on the other side confirms it.
-- side: 0 = the first team listed (or first singles player), 1 = the other
create or replace function public.league_submit(p_week int, p_game text, p_a text, p_b text, p_ns text default '') returns void
language plpgsql security definer set search_path = public as $$
declare me int; ps int[]; side int; a int; b int; pth text; cur jsonb;
begin
  if p_ns not in ('', 't/') then raise exception 'bad request'; end if;
  me := league_me(p_ns);
  if me is null then raise exception 'Your email isn''t on this league''s player list. Ask George or Vikas to add it.'; end if;
  ps := league_game_players(p_week, p_game);
  if ps is null then raise exception 'Game not found.'; end if;
  if not (me = any(ps)) then raise exception 'You can only enter scores for your own games.'; end if;
  side := case when array_position(ps, me) <= array_length(ps,1)/2 then 0 else 1 end;
  pth := p_ns || 'league/w' || (p_week + 1);
  select data into cur from docs where path = pth for update;
  if cur is null then cur := '{"s":{},"sub":{}}'::jsonb; end if;
  if coalesce((cur ->> 'off')::boolean, false) then raise exception 'There''s no play this week.'; end if;
  if cur -> 'p' is null then cur := jsonb_set(cur, '{p}', '{}'::jsonb); end if;
  if coalesce(p_a,'') = '' and coalesce(p_b,'') = '' then
    cur := cur #- array['p', p_game];
  else
    if p_a !~ '^\d{1,2}$' or p_b !~ '^\d{1,2}$' then raise exception 'Enter both scores as numbers.'; end if;
    a := p_a::int; b := p_b::int;
    if a = b then raise exception 'A game can''t end in a tie.'; end if;
    cur := jsonb_set(cur, array['p', p_game], jsonb_build_object('v', jsonb_build_array(a::text, b::text), 'side', side, 'by', me, 'at', extract(epoch from now())::bigint));
  end if;
  insert into docs (path, data, updated_at) values (pth, cur, now())
  on conflict (path) do update set data = excluded.data, updated_at = now();
end $$;

-- someone on the other side confirms the waiting score; it then counts
create or replace function public.league_verify(p_week int, p_game text, p_ns text default '') returns void
language plpgsql security definer set search_path = public as $$
declare me int; ps int[]; side int; pth text; cur jsonb; pend jsonb;
begin
  if p_ns not in ('', 't/') then raise exception 'bad request'; end if;
  me := league_me(p_ns);
  if me is null then raise exception 'Your email isn''t on this league''s player list.'; end if;
  ps := league_game_players(p_week, p_game);
  if ps is null or not (me = any(ps)) then raise exception 'You can only confirm scores for your own games.'; end if;
  side := case when array_position(ps, me) <= array_length(ps,1)/2 then 0 else 1 end;
  pth := p_ns || 'league/w' || (p_week + 1);
  select data into cur from docs where path = pth for update;
  pend := cur -> 'p' -> p_game;
  if pend is null then raise exception 'There''s no score waiting to be confirmed.'; end if;
  if (pend ->> 'side')::int = side then raise exception 'The other side has to confirm this score.'; end if;
  if cur -> 's' is null then cur := jsonb_set(cur, '{s}', '{}'::jsonb); end if;
  cur := jsonb_set(cur, array['s', p_game], pend -> 'v');
  if cur -> 'ok' is null then cur := jsonb_set(cur, '{ok}', '{}'::jsonb); end if;
  cur := jsonb_set(cur, array['ok', p_game], jsonb_build_object('by', pend -> 'by', 'conf', me));
  cur := cur #- array['p', p_game];
  update docs set data = cur, updated_at = now() where path = pth;
end $$;

drop function if exists public.league_score(int, text, text, text, text);
revoke all on function public.league_submit(int, text, text, text, text) from public;
revoke all on function public.league_verify(int, text, text) from public;
grant execute on function public.league_me(text) to authenticated;
grant execute on function public.league_submit(int, text, text, text, text) to authenticated;
grant execute on function public.league_verify(int, text, text) to authenticated;
grant execute on function public.league_game_players(int, text) to authenticated;
select 'League player scoring is set up' as done;
