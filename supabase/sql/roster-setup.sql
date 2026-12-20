-- Kitchen Circuit: signed-in players can see who has registered for an event (names only, no emails or phone numbers).
-- Run once in Supabase > SQL Editor. Safe to run again.
create or replace function public.event_roster(p_event text)
returns table (division text, team_name text, p1_name text, p2_name text, accepted boolean, status text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.division, r.team_name, a.name, coalesce(b.name, nullif(r.partner_name, '')), r.p2 is not null, r.status, r.created_at
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where r.event_id = p_event and r.status <> 'withdrawn' and auth.uid() is not null
  order by r.division, r.created_at;
$$;
revoke all on function public.event_roster(text) from public;
grant execute on function public.event_roster(text) to authenticated;
