-- Kitchen Circuit: DUPR singles rating on player profiles.
-- Run once in Supabase > SQL Editor. Safe to run again.
alter table public.players add column if not exists dupr_singles numeric(4,3);

-- scorekeepers: every team for an event with both players' details (now with singles ratings)
drop function if exists public.admin_regs(text);
create function public.admin_regs(p_event text)
returns table (id uuid, division text, status text, paid boolean, team_name text, slot text, note text, created_at timestamptz,
               p1_name text, p1_email text, p1_phone text, p1_dupr text, p1_rating numeric,
               p2_name text, p2_email text, p2_phone text, p2_dupr text, p2_rating numeric, partner_email text, partner_name text,
               p1_singles numeric, p2_singles numeric)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  return query select r.id, r.division, r.status, r.paid, r.team_name, r.slot, r.note, r.created_at,
    a.name, a.email, a.phone, a.dupr_id, a.dupr_rating, b.name, b.email, b.phone, b.dupr_id, b.dupr_rating, r.partner_email, r.partner_name,
    a.dupr_singles, b.dupr_singles
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where r.event_id = p_event order by r.division, r.created_at;
end $$;
revoke all on function public.admin_regs(text) from public;
grant execute on function public.admin_regs(text) to authenticated;
