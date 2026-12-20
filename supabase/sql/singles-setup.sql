-- Kitchen Circuit: singles divisions on the registration page.
-- A division counts as singles when its name contains "singles" (or it has "singles": true).
-- Singles sign-ups need no partner email. Run once in Supabase > SQL Editor. Safe to run again.
create or replace function public.register_team(p_event text, p_div text, p_partner_email text, p_partner_name text, p_team_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare ev events; dv jsonb; me players; cap int; active int; new_id uuid; pe text := lower(trim(coalesce(p_partner_email, ''))); solo boolean;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into me from players where id = auth.uid();
  if me.id is null or me.name = '' or me.dupr_id = '' then raise exception 'Finish your profile first (name and DUPR ID).'; end if;
  select * into ev from events where id = p_event;
  if ev.id is null or ev.status <> 'open' then raise exception 'Registration for this event is not open.'; end if;
  select d into dv from jsonb_array_elements(ev.divisions) d where d ->> 'key' = p_div;
  if dv is null then raise exception 'That division is not part of this event.'; end if;
  solo := coalesce(dv ->> 'singles', '') = 'true' or coalesce(dv ->> 'name', '') ~* 'singles';
  if not solo then
    if pe = '' or pe !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Enter your partner''s email.'; end if;
    if pe = lower(me.email) then raise exception 'Your partner needs their own email.'; end if;
  end if;
  perform pg_advisory_xact_lock(hashtext(p_event || '/' || p_div));
  if reg_taken(p_event, p_div, me.id, me.email) then raise exception 'You are already registered in this division.'; end if;
  if not solo and reg_taken(p_event, p_div, coalesce((select id from players where lower(email) = pe), '00000000-0000-0000-0000-000000000000'::uuid), pe) then
    raise exception 'Your partner is already on a team in this division.'; end if;
  cap := coalesce((dv ->> 'cap')::int, 0);
  select count(*) into active from registrations where event_id = p_event and division = p_div and status in ('pending','confirmed');
  insert into registrations (event_id, division, p1, partner_email, partner_name, team_name, status)
  values (p_event, p_div, me.id, case when solo then null else pe end, case when solo then '' else left(trim(coalesce(p_partner_name, '')), 60) end,
          case when solo then '' else left(trim(coalesce(p_team_name, '')), 40) end,
          case when cap > 0 and active >= cap then 'waitlist' else 'pending' end)
  returning id into new_id;
  return new_id;
end $$;
revoke all on function public.register_team(text, text, text, text, text) from public;
grant execute on function public.register_team(text, text, text, text, text) to authenticated;
