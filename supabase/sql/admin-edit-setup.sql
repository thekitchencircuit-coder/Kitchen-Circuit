-- Organizer tools in the Sign-ups tab (deployed Dec 24, 2026):
--   admin_merge_team: two players who each registered and invited the other -> one team, duplicate withdrawn
--   admin_player_edit: fix a player's name, phone, DUPR ID or ratings
--   admin_reg_edit: fix a team name, or the invited partner's name/email before they accept
-- Sign-in emails live in Supabase Auth and are not changed here.

create or replace function public.admin_merge_team(p_keep uuid, p_dup uuid) returns text
language plpgsql security definer set search_path = public as $$
declare k registrations; d registrations;
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  select * into k from registrations where id = p_keep for update;
  select * into d from registrations where id = p_dup for update;
  if k.id is null or d.id is null then raise exception 'Registration not found'; end if;
  if k.id = d.id then raise exception 'Pick two different registrations'; end if;
  if k.event_id <> d.event_id or k.division <> d.division then raise exception 'Both registrations must be in the same division'; end if;
  if k.status = 'withdrawn' or d.status = 'withdrawn' then raise exception 'One of them is already withdrawn'; end if;
  if k.p2 is not null then raise exception 'The team you keep already has a partner'; end if;
  if d.p2 is not null then raise exception 'The other registration already has a partner, so it can''t be merged'; end if;
  if k.p1 = d.p1 then raise exception 'Both registrations are the same player'; end if;
  update registrations set status = 'withdrawn', slot = null,
    note = trim(coalesce(note, '') || ' Merged into the team with registration ' || left(p_keep::text, 8) || '.') where id = p_dup;
  update registrations set p2 = d.p1,
    paid = k.paid or d.paid, pay_sent_at = coalesce(k.pay_sent_at, d.pay_sent_at),
    team_name = coalesce(nullif(k.team_name, ''), nullif(d.team_name, ''), k.team_name)
  where id = p_keep;
  return 'merged';
end $$;

create or replace function public.admin_player_edit(p_reg uuid, p_who int, p_patch jsonb) returns text
language plpgsql security definer set search_path = public as $$
declare r registrations; pid uuid;
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  select * into r from registrations where id = p_reg;
  if r.id is null then raise exception 'Registration not found'; end if;
  pid := case when p_who = 2 then r.p2 else r.p1 end;
  if pid is null then raise exception 'That player hasn''t joined yet'; end if;
  update players set
    name = case when p_patch ? 'name' then left(trim(p_patch->>'name'), 60) else name end,
    phone = case when p_patch ? 'phone' then left(trim(p_patch->>'phone'), 30) else phone end,
    dupr_id = case when p_patch ? 'dupr_id' then nullif(upper(left(trim(p_patch->>'dupr_id'), 20)), '') else dupr_id end,
    dupr_rating = case when p_patch ? 'dupr_rating' then nullif(p_patch->>'dupr_rating', '')::numeric else dupr_rating end,
    dupr_singles = case when p_patch ? 'dupr_singles' then nullif(p_patch->>'dupr_singles', '')::numeric else dupr_singles end
  where id = pid;
  return 'saved';
end $$;

create or replace function public.admin_reg_edit(p_reg uuid, p_patch jsonb) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  update registrations set
    partner_email = case when p_patch ? 'partner_email' and p2 is null then nullif(lower(trim(p_patch->>'partner_email')), '') else partner_email end,
    partner_name = case when p_patch ? 'partner_name' and p2 is null then left(trim(p_patch->>'partner_name'), 60) else partner_name end,
    team_name = case when p_patch ? 'team_name' then left(trim(p_patch->>'team_name'), 40) else team_name end
  where id = p_reg;
  if not found then raise exception 'Registration not found'; end if;
  return 'saved';
end $$;
