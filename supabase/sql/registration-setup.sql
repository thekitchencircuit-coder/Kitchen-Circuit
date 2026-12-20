-- Kitchen Circuit player registration. Paste into Supabase > SQL Editor and Run.
-- Adds new tables only. The scoreboard's docs, editors and refs tables are not changed.

create extension if not exists pgcrypto;

-- one row per signed-in player (Google sign-in)
create table if not exists public.players (
  id uuid primary key references auth.users (id) on delete cascade,
  email text not null,
  name text not null default '',
  phone text not null default '',
  dupr_id text not null default '',
  dupr_rating numeric(4,3),
  updated_at timestamptz not null default now()
);

-- tournaments players can register for
-- divisions: [{"key":"md9","name":"MD DUPR 9","cap":15,"max":9}]  (cap = teams, max = combined team DUPR, optional)
create table if not exists public.events (
  id text primary key,
  name text not null,
  date date,
  status text not null default 'draft' check (status in ('draft','open','closed')),
  info text not null default '',
  pay text not null default '',
  divisions jsonb not null default '[]',
  created_at timestamptz not null default now()
);

create table if not exists public.registrations (
  id uuid primary key default gen_random_uuid(),
  event_id text not null references public.events (id) on delete cascade,
  division text not null,
  p1 uuid not null references public.players (id) on delete cascade,
  p2 uuid references public.players (id) on delete set null,
  partner_email text,
  partner_name text not null default '',
  team_name text not null default '',
  status text not null default 'pending' check (status in ('pending','waitlist','confirmed','withdrawn')),
  paid boolean not null default false,
  slot text,
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists registrations_event on public.registrations (event_id, division, created_at);

alter table public.players enable row level security;
alter table public.events enable row level security;
alter table public.registrations enable row level security;

create or replace function public.my_email() returns text language sql stable as $$
  select lower(coalesce(auth.jwt() ->> 'email', ''));
$$;

-- players: read and edit your own profile; scorekeepers read everyone
drop policy if exists players_read on public.players;
create policy players_read on public.players for select to authenticated using (id = auth.uid() or public.is_editor());
drop policy if exists players_insert on public.players;
create policy players_insert on public.players for insert to authenticated with check (id = auth.uid());
drop policy if exists players_update on public.players;
create policy players_update on public.players for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

-- events: anyone can see open or closed events; scorekeepers see drafts and edit
drop policy if exists events_read on public.events;
create policy events_read on public.events for select to anon, authenticated using (status <> 'draft' or public.is_editor());
drop policy if exists events_write on public.events;
create policy events_write on public.events for all to authenticated using (public.is_editor()) with check (public.is_editor());

-- registrations: read your own team (or an invite to your email); scorekeepers read all. Changes go through the functions below.
drop policy if exists regs_read on public.registrations;
create policy regs_read on public.registrations for select to authenticated
  using (p1 = auth.uid() or p2 = auth.uid() or lower(partner_email) = public.my_email() or public.is_editor());

grant select, insert, update on public.players to authenticated;
grant select on public.events to anon, authenticated;
grant insert, update, delete on public.events to authenticated;
grant select on public.registrations to authenticated;

-- is this player already on an active team in this division?
create or replace function public.reg_taken(p_event text, p_div text, p_uid uuid, p_email text, p_skip uuid default null) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from registrations r where r.event_id = p_event and r.division = p_div and r.status <> 'withdrawn'
    and (p_skip is null or r.id <> p_skip)
    and (r.p1 = p_uid or r.p2 = p_uid or (p_email <> '' and lower(r.partner_email) = lower(p_email) and r.p2 is null)));
$$;

-- spots taken per division (public, no names)
create or replace function public.reg_counts(p_event text)
returns table (division text, teams int, waitlist int)
language sql stable security definer set search_path = public as $$
  select r.division, count(*) filter (where r.status in ('pending','confirmed'))::int, count(*) filter (where r.status = 'waitlist')::int
  from registrations r where r.event_id = p_event group by r.division;
$$;

-- register a team. The signed-in player is player 1; the partner is invited by email and accepts when they sign in.
create or replace function public.register_team(p_event text, p_div text, p_partner_email text, p_partner_name text, p_team_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare ev events; dv jsonb; me players; cap int; active int; new_id uuid; pe text := lower(trim(coalesce(p_partner_email, '')));
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into me from players where id = auth.uid();
  if me.id is null or me.name = '' or me.dupr_id = '' then raise exception 'Finish your profile first (name and DUPR ID).'; end if;
  select * into ev from events where id = p_event;
  if ev.id is null or ev.status <> 'open' then raise exception 'Registration for this event is not open.'; end if;
  select d into dv from jsonb_array_elements(ev.divisions) d where d ->> 'key' = p_div;
  if dv is null then raise exception 'That division is not part of this event.'; end if;
  if pe = '' or pe !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Enter your partner''s email.'; end if;
  if pe = lower(me.email) then raise exception 'Your partner needs their own email.'; end if;
  perform pg_advisory_xact_lock(hashtext(p_event || '/' || p_div));
  if reg_taken(p_event, p_div, me.id, me.email) then raise exception 'You are already on a team in this division.'; end if;
  if reg_taken(p_event, p_div, coalesce((select id from players where lower(email) = pe), '00000000-0000-0000-0000-000000000000'::uuid), pe) then
    raise exception 'Your partner is already on a team in this division.'; end if;
  cap := coalesce((dv ->> 'cap')::int, 0);
  select count(*) into active from registrations where event_id = p_event and division = p_div and status in ('pending','confirmed');
  insert into registrations (event_id, division, p1, partner_email, partner_name, team_name, status)
  values (p_event, p_div, me.id, pe, left(trim(coalesce(p_partner_name, '')), 60), left(trim(coalesce(p_team_name, '')), 40),
          case when cap > 0 and active >= cap then 'waitlist' else 'pending' end)
  returning id into new_id;
  return new_id;
end $$;

-- partner accepts an invite sent to their email
create or replace function public.accept_invite(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r registrations; me players;
begin
  select * into me from players where id = auth.uid();
  if me.id is null or me.name = '' or me.dupr_id = '' then raise exception 'Finish your profile first (name and DUPR ID).'; end if;
  select * into r from registrations where id = p_id and lower(partner_email) = lower(me.email) and p2 is null and status <> 'withdrawn';
  if r.id is null then raise exception 'This invite is no longer open.'; end if;
  if reg_taken(r.event_id, r.division, me.id, '', r.id) then raise exception 'You are already on another team in this division.'; end if;
  update registrations set p2 = me.id, updated_at = now() where id = p_id;
end $$;

-- partner says no: player 1 can then invite someone else
create or replace function public.decline_invite(p_id uuid) returns void
language sql security definer set search_path = public as $$
  update registrations set partner_email = null, partner_name = '', updated_at = now()
  where id = p_id and lower(partner_email) = public.my_email() and p2 is null;
$$;

-- player 1 changes the partner invite (only before someone has accepted)
create or replace function public.change_partner(p_id uuid, p_email text, p_name text) returns void
language plpgsql security definer set search_path = public as $$
declare r registrations; pe text := lower(trim(coalesce(p_email, '')));
begin
  select * into r from registrations where id = p_id and p1 = auth.uid() and status <> 'withdrawn';
  if r.id is null then raise exception 'Team not found.'; end if;
  if r.p2 is not null then raise exception 'Your partner already accepted. Withdraw and re-register to change partners.'; end if;
  if pe = '' or pe !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Enter your partner''s email.'; end if;
  if reg_taken(r.event_id, r.division, coalesce((select id from players where lower(email) = pe), '00000000-0000-0000-0000-000000000000'::uuid), pe, r.id) then
    raise exception 'That player is already on a team in this division.'; end if;
  update registrations set partner_email = pe, partner_name = left(trim(coalesce(p_name, '')), 60), updated_at = now() where id = p_id;
end $$;

-- either player withdraws the team; the first waitlisted team moves up
create or replace function public.withdraw_team(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r registrations; nxt uuid;
begin
  select * into r from registrations where id = p_id and (p1 = auth.uid() or p2 = auth.uid()) and status <> 'withdrawn';
  if r.id is null then raise exception 'Team not found.'; end if;
  perform pg_advisory_xact_lock(hashtext(r.event_id || '/' || r.division));
  update registrations set status = 'withdrawn', updated_at = now() where id = p_id;
  if r.status <> 'waitlist' then
    select id into nxt from registrations where event_id = r.event_id and division = r.division and status = 'waitlist' order by created_at limit 1;
    if nxt is not null then update registrations set status = 'pending', updated_at = now() where id = nxt; end if;
  end if;
end $$;

-- the signed-in player's teams and invites, with partner names
drop function if exists public.my_regs();
create or replace function public.my_regs()
returns table (id uuid, event_id text, division text, status text, paid boolean, team_name text, role text,
               partner_name text, partner_email text, partner_dupr text, p1_name text, accepted boolean, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, r.event_id, r.division, r.status, r.paid, r.team_name,
    case when r.p1 = auth.uid() then 'captain' when r.p2 = auth.uid() then 'partner' else 'invite' end,
    case when r.p1 = auth.uid() then coalesce(b.name, r.partner_name) else a.name end,
    case when r.p1 = auth.uid() then r.partner_email else a.email end,
    case when r.p1 = auth.uid() then coalesce(b.dupr_id, '') else a.dupr_id end,
    a.name, r.p2 is not null, r.created_at
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where (r.p1 = auth.uid() or r.p2 = auth.uid() or (lower(r.partner_email) = public.my_email() and r.p2 is null))
    and r.status <> 'withdrawn'
  order by r.created_at;
$$;

-- scorekeepers: every team for an event with both players' details
create or replace function public.admin_regs(p_event text)
returns table (id uuid, division text, status text, paid boolean, team_name text, slot text, note text, created_at timestamptz,
               p1_name text, p1_email text, p1_phone text, p1_dupr text, p1_rating numeric,
               p2_name text, p2_email text, p2_phone text, p2_dupr text, p2_rating numeric, partner_email text, partner_name text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  return query select r.id, r.division, r.status, r.paid, r.team_name, r.slot, r.note, r.created_at,
    a.name, a.email, a.phone, a.dupr_id, a.dupr_rating, b.name, b.email, b.phone, b.dupr_id, b.dupr_rating, r.partner_email, r.partner_name
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where r.event_id = p_event order by r.division, r.created_at;
end $$;

-- scorekeepers: change status, paid, roster slot or note
create or replace function public.admin_set(p_id uuid, p_status text, p_paid boolean, p_slot text, p_note text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  update registrations set status = coalesce(p_status, status), paid = coalesce(p_paid, paid),
    slot = case when p_slot is null then slot when p_slot = '' then null else p_slot end,
    note = coalesce(p_note, note), updated_at = now() where id = p_id;
end $$;

revoke all on function public.reg_taken(text, text, uuid, text, uuid) from public;
revoke all on function public.register_team(text, text, text, text, text) from public;
revoke all on function public.accept_invite(uuid) from public;
revoke all on function public.decline_invite(uuid) from public;
revoke all on function public.change_partner(uuid, text, text) from public;
revoke all on function public.withdraw_team(uuid) from public;
revoke all on function public.my_regs() from public;
revoke all on function public.admin_regs(text) from public;
revoke all on function public.admin_set(uuid, text, boolean, text, text) from public;
grant execute on function public.reg_counts(text) to anon, authenticated;
grant execute on function public.my_email() to authenticated;
grant execute on function public.register_team(text, text, text, text, text) to authenticated;
grant execute on function public.accept_invite(uuid) to authenticated;
grant execute on function public.decline_invite(uuid) to authenticated;
grant execute on function public.change_partner(uuid, text, text) to authenticated;
grant execute on function public.withdraw_team(uuid) to authenticated;
grant execute on function public.my_regs() to authenticated;
grant execute on function public.admin_regs(text) to authenticated;
grant execute on function public.admin_set(uuid, text, boolean, text, text) to authenticated;

-- Safety check: Google sign-in means anyone can now be "signed in".
-- This lists the access rules on the scoreboard tables. Every write rule, and every read rule on private_docs,
-- should mention is_editor or is_ref. Send Claude a screenshot of the result.
select tablename, policyname, cmd, coalesce(qual, '') as using_rule, coalesce(with_check, '') as check_rule
from pg_policies where schemaname = 'public' and tablename in ('docs', 'private_docs', 'editors', 'refs')
order by tablename, cmd, policyname;
