-- Kitchen Circuit: anyone can see the roster on the tournament page, without signing in.
-- Names and team names only. An invited partner's name stays hidden until they accept.
-- Run once in Supabase > SQL Editor. Safe to run again.
create or replace function public.public_roster(p_event text)
returns table (division text, team_name text, p1_name text, p2_name text, status text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.division, r.team_name, a.name, b.name, case when r.status = 'waitlist' then 'waitlist' else 'in' end, r.created_at
  from registrations r join events e on e.id = r.event_id join players a on a.id = r.p1 left join players b on b.id = r.p2
  where r.event_id = p_event and e.status <> 'draft' and r.status <> 'withdrawn'
  order by r.division, r.created_at;
$$;
revoke all on function public.public_roster(text) from public;
grant execute on function public.public_roster(text) to anon, authenticated;
