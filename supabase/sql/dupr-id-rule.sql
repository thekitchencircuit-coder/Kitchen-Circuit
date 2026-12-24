-- Kitchen Circuit: who needs a DUPR ID.
-- Advanced (DUPR rated) divisions: every player. Other divisions: only players who have a DUPR rating; NR players self rate.
-- Run AFTER registration-setup, singles-setup and partners-setup (running those again puts the old rule back). Safe to run again.

-- null when the player is fine for this division, otherwise what to tell them
create or replace function public.dupr_id_problem(me players, dv jsonb) returns text language sql immutable as $$
  select case
    when trim(coalesce(me.dupr_id, '')) <> '' then null
    when coalesce(dv ->> 'name', '') ~* 'advanced' then 'Advanced divisions are DUPR rated, so you need a DUPR ID. Add it to your profile first.'
    when me.dupr_rating is not null or me.dupr_singles is not null then 'Add your DUPR ID to your profile first.'
    else null end
$$;

-- register_team and lfp_add: swap the old "everyone needs an ID" check for the rule above
do $do$
declare fn text; src text; out_ text;
  old_ text := 'if me.id is null or me.name = '''' or me.dupr_id = '''' then raise exception ''Finish your profile first (name and DUPR ID).''; end if;';
  new_ text := 'if me.id is null or me.name = '''' then raise exception ''Finish your profile first.''; end if;';
  div_ text := 'if dv is null then raise exception ''That division is not part of this event.''; end if;';
begin
  foreach fn in array array['public.register_team(text,text,text,text,text)', 'public.lfp_add(text,text,text)'] loop
    src := pg_get_functiondef(fn::regprocedure);
    if position('dupr_id_problem' in src) > 0 then continue; end if;
    if position(old_ in src) = 0 or position(div_ in src) = 0 then raise exception 'Unexpected version of %', fn; end if;
    out_ := replace(replace(src, old_, new_), div_, div_ || E'\n  if dupr_id_problem(me, dv) is not null then raise exception ''%'', dupr_id_problem(me, dv); end if;');
    execute out_;
  end loop;
end $do$;

create or replace function public.accept_invite(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare r registrations; me players; dv jsonb;
begin
  select * into me from players where id = auth.uid();
  if me.id is null or me.name = '' then raise exception 'Finish your profile first.'; end if;
  select * into r from registrations where id = p_id and lower(partner_email) = lower(me.email) and p2 is null and status <> 'withdrawn';
  if r.id is null then raise exception 'This invite is no longer open.'; end if;
  select d into dv from events e, jsonb_array_elements(e.divisions) d where e.id = r.event_id and d ->> 'key' = r.division limit 1;
  if dupr_id_problem(me, dv) is not null then raise exception '%', dupr_id_problem(me, dv); end if;
  if reg_taken(r.event_id, r.division, me.id, '', r.id) then raise exception 'You are already on another team in this division.'; end if;
  update registrations set p2 = me.id, updated_at = now() where id = p_id;
end $$;
