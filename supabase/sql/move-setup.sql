-- Kitchen Circuit: let scorekeepers move a registered team to another division of the same event.
-- Run once in Supabase > SQL Editor. Safe to run again.
--
-- admin_move(team id, new division key):
--   * scorekeepers only
--   * the new division must exist in the same event and must not switch between singles and doubles
--   * neither player can already be in the new division
--   * the team keeps its status, payment, waiver and team name; its roster spot is cleared
--   * a full division is allowed only when p_force is true (the Sign-ups tab asks first)

drop function if exists public.admin_move(uuid, text, boolean);
create function public.admin_move(p_id uuid, p_division text, p_force boolean default false) returns text
language plpgsql security definer set search_path = public as $$
declare
  r registrations%rowtype;
  ev events%rowtype;
  dv_old jsonb;
  dv_new jsonb;
  solo_old boolean;
  solo_new boolean;
  cap int;
  used int;
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  select * into r from registrations where id = p_id for update;
  if not found then raise exception 'Team not found'; end if;
  if r.status = 'withdrawn' then raise exception 'This team has withdrawn'; end if;
  if r.division = p_division then return 'same'; end if;
  select * into ev from events where id = r.event_id;
  select d into dv_old from jsonb_array_elements(ev.divisions) d where d ->> 'key' = r.division;
  select d into dv_new from jsonb_array_elements(ev.divisions) d where d ->> 'key' = p_division;
  if dv_new is null then raise exception 'That division is not part of this event'; end if;
  solo_old := coalesce(dv_old ->> 'singles', '') = 'true' or coalesce(dv_old ->> 'name', '') ~* 'singles';
  solo_new := coalesce(dv_new ->> 'singles', '') = 'true' or coalesce(dv_new ->> 'name', '') ~* 'singles';
  if solo_old <> solo_new then raise exception 'Can''t move between singles and doubles'; end if;
  if public.reg_taken(r.event_id, p_division, r.p1, '', r.id)
     or (r.p2 is not null and public.reg_taken(r.event_id, p_division, r.p2, '', r.id))
     or (r.p2 is null and coalesce(r.partner_email, '') <> '' and exists (
          select 1 from registrations x join players a on a.id = x.p1 left join players b on b.id = x.p2
          where x.event_id = r.event_id and x.division = p_division and x.status <> 'withdrawn' and x.id <> r.id
            and (lower(a.email) = lower(r.partner_email) or lower(coalesce(b.email, '')) = lower(r.partner_email)))) then
    raise exception 'A player on this team is already in that division';
  end if;
  cap := coalesce(nullif(dv_new ->> 'cap', '')::int, 0);
  if cap > 0 and r.status in ('pending', 'confirmed') and not coalesce(p_force, false) then
    select count(*) into used from registrations x
      where x.event_id = r.event_id and x.division = p_division and x.status in ('pending', 'confirmed');
    if used >= cap then return 'full'; end if;
  end if;
  update registrations set division = p_division, slot = null, updated_at = now() where id = p_id;
  if to_regclass('public.lfp') is not null then
    execute 'delete from public.lfp where event_id = $1 and division = $2 and player in ($3, $4)' using r.event_id, p_division, r.p1, r.p2;
  end if;
  return 'moved';
end $$;

revoke all on function public.admin_move(uuid, text, boolean) from public;
grant execute on function public.admin_move(uuid, text, boolean) to authenticated;
