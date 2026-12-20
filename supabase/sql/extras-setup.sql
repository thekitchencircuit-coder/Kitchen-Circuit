-- Kitchen Circuit: waiver, "I've sent my e-transfer", and registration close dates.
-- Run once in Supabase > SQL Editor, after the earlier scripts. Safe to run again.

alter table public.players add column if not exists waiver_at timestamptz;
alter table public.registrations add column if not exists pay_sent_at timestamptz;
alter table public.events add column if not exists closes date;

-- player taps "I've sent my e-transfer"
create or replace function public.mark_pay_sent(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update registrations set pay_sent_at = coalesce(pay_sent_at, now()), updated_at = now()
  where id = p_id and (p1 = auth.uid() or p2 = auth.uid()) and status <> 'withdrawn' and not paid;
  if not found then raise exception 'Team not found.'; end if;
end $$;
revoke all on function public.mark_pay_sent(uuid) from public;
grant execute on function public.mark_pay_sent(uuid) to authenticated;

-- register a team (same as before, plus the event's close date)
create or replace function public.register_team(p_event text, p_div text, p_partner_email text, p_partner_name text, p_team_name text)
returns uuid language plpgsql security definer set search_path = public as $$
declare ev events; dv jsonb; me players; cap int; active int; new_id uuid; pe text := lower(trim(coalesce(p_partner_email, ''))); solo boolean;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into me from players where id = auth.uid();
  if me.id is null or me.name = '' or me.dupr_id = '' then raise exception 'Finish your profile first (name and DUPR ID).'; end if;
  select * into ev from events where id = p_event;
  if ev.id is null or ev.status <> 'open' then raise exception 'Registration for this event is not open.'; end if;
  if ev.closes is not null and (now() at time zone 'America/Vancouver')::date > ev.closes then raise exception 'Registration for this event has closed.'; end if;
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

-- the signed-in player's teams and invites (now with payment-sent time)
drop function if exists public.my_regs();
create function public.my_regs()
returns table (id uuid, event_id text, division text, status text, paid boolean, team_name text, role text,
               partner_name text, partner_email text, partner_dupr text, p1_name text, accepted boolean, created_at timestamptz,
               pay_sent_at timestamptz)
language sql stable security definer set search_path = public as $$
  select r.id, r.event_id, r.division, r.status, r.paid, r.team_name,
    case when r.p1 = auth.uid() then 'captain' when r.p2 = auth.uid() then 'partner' else 'invite' end,
    case when r.p1 = auth.uid() then coalesce(b.name, r.partner_name) else a.name end,
    case when r.p1 = auth.uid() then r.partner_email else a.email end,
    case when r.p1 = auth.uid() then coalesce(b.dupr_id, '') else a.dupr_id end,
    a.name, r.p2 is not null, r.created_at, r.pay_sent_at
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where (r.p1 = auth.uid() or r.p2 = auth.uid() or (lower(r.partner_email) = public.my_email() and r.p2 is null))
    and r.status <> 'withdrawn'
  order by r.created_at;
$$;
revoke all on function public.my_regs() from public;
grant execute on function public.my_regs() to authenticated;

-- scorekeepers: every team for an event (now with waiver and payment-sent times)
drop function if exists public.admin_regs(text);
create function public.admin_regs(p_event text)
returns table (id uuid, division text, status text, paid boolean, team_name text, slot text, note text, created_at timestamptz,
               p1_name text, p1_email text, p1_phone text, p1_dupr text, p1_rating numeric,
               p2_name text, p2_email text, p2_phone text, p2_dupr text, p2_rating numeric, partner_email text, partner_name text,
               p1_singles numeric, p2_singles numeric,
               p1_nr_d boolean, p1_self_d numeric, p1_nr_s boolean, p1_self_s numeric,
               p2_nr_d boolean, p2_self_d numeric, p2_nr_s boolean, p2_self_s numeric,
               pay_sent_at timestamptz, p1_waiver timestamptz, p2_waiver timestamptz)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  return query select r.id, r.division, r.status, r.paid, r.team_name, r.slot, r.note, r.created_at,
    a.name, a.email, a.phone, a.dupr_id, a.dupr_rating, b.name, b.email, b.phone, b.dupr_id, b.dupr_rating, r.partner_email, r.partner_name,
    a.dupr_singles, b.dupr_singles,
    a.nr_d, a.self_d, a.nr_s, a.self_s, b.nr_d, b.self_d, b.nr_s, b.self_s,
    r.pay_sent_at, a.waiver_at, b.waiver_at
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where r.event_id = p_event order by r.division, r.created_at;
end $$;
revoke all on function public.admin_regs(text) from public;
grant execute on function public.admin_regs(text) to authenticated;

-- email alerts (same as alerts-setup.sql, plus an alert when a player says they've paid)
create or replace function public.reg_alert() returns trigger
language plpgsql security definer set search_path = public as $$
declare ev events; kind text; dname text; cap int := 0; act int := 0; wl int := 0; npaid int := 0;
        n1 text; n2 text; ph1 text; ph2 text; board text; subj text; html text; e text;
begin
  if tg_op = 'INSERT' then
    kind := case when new.status = 'waitlist' then 'Waitlist sign-up' else 'New sign-up' end;
  elsif old.status = 'waitlist' and new.status in ('pending', 'confirmed') then kind := 'Moved up from waitlist';
  elsif new.status = 'withdrawn' and old.status <> 'withdrawn' then kind := 'Withdrawn';
  elsif old.p2 is null and new.p2 is not null then kind := 'Partner accepted';
  elsif old.pay_sent_at is null and new.pay_sent_at is not null then kind := 'Says payment sent';
  else return new;
  end if;

  select * into ev from events where id = new.event_id;
  select d ->> 'name', coalesce((d ->> 'cap')::int, 0) into dname, cap
    from jsonb_array_elements(coalesce(ev.divisions, '[]'::jsonb)) d where d ->> 'key' = new.division limit 1;
  select count(*) filter (where r.status in ('pending', 'confirmed')), count(*) filter (where r.status = 'waitlist'),
         count(*) filter (where r.status in ('pending', 'confirmed') and r.paid)
    into act, wl, npaid from registrations r where r.event_id = new.event_id and r.division = new.division;
  select name, phone into n1, ph1 from players where id = new.p1;
  select name, phone into n2, ph2 from players where id = new.p2;
  n2 := coalesce(n2, nullif(new.partner_name, ''), new.partner_email);
  board := 'https://kitchen-circuit.vercel.app/' ||
           case when ev.date is null then '' else '?e=' || lower(to_char(ev.date, 'Mon')) || extract(day from ev.date)::int end;

  subj := kind || ': ' || coalesce(n1, '?') || coalesce(' & ' || n2, '') || ' · ' || coalesce(dname, new.division);
  e := public.reg_alert_esc(coalesce(ev.name, new.event_id));
  html := '<div style="font-family:Arial,sans-serif;font-size:15px;line-height:1.5">'
    || '<h2 style="margin:0 0 8px">' || public.reg_alert_esc(kind) || '</h2>'
    || '<p style="margin:0 0 12px"><b>' || public.reg_alert_esc(coalesce(dname, new.division)) || '</b> · ' || e || '</p>'
    || '<table style="border-collapse:collapse">'
    || '<tr><td style="padding:2px 12px 2px 0;color:#666">Player 1</td><td>' || public.reg_alert_esc(n1) || coalesce(' · ' || public.reg_alert_esc(ph1), '') || '</td></tr>'
    || case when n2 is null then '' else '<tr><td style="padding:2px 12px 2px 0;color:#666">Player 2</td><td>' || public.reg_alert_esc(n2)
         || coalesce(' · ' || public.reg_alert_esc(ph2), '') || case when new.p2 is null then ' (invited, not accepted yet)' else '' end || '</td></tr>' end
    || case when coalesce(new.team_name, '') = '' then '' else '<tr><td style="padding:2px 12px 2px 0;color:#666">Team name</td><td>' || public.reg_alert_esc(new.team_name) || '</td></tr>' end
    || '<tr><td style="padding:2px 12px 2px 0;color:#666">Division now</td><td>' || act || case when cap > 0 then ' / ' || cap else '' end
         || ' registered · ' || npaid || ' paid' || case when wl > 0 then ' · ' || wl || ' on waitlist' else '' end || '</td></tr>'
    || '</table>'
    || case when kind = 'Says payment sent' then '<p style="margin:12px 0 0;color:#9a6700"><b>Check your e-transfers,</b> then mark them paid on the Sign-ups tab.</p>' else '' end
    || case when kind = 'Moved up from waitlist' then '<p style="margin:12px 0 0;color:#9a6700"><b>Text them:</b> a spot opened up and they now need to pay to hold it.</p>' else '' end
    || '<p style="margin:14px 0 0"><a href="' || board || '">Open the Sign-ups tab</a></p></div>';

  perform public.reg_alert_send(subj, html);
  return new;
exception when others then
  raise warning 'reg alert skipped: %', sqlerrm;
  return new;
end $$;

drop trigger if exists reg_alert on public.registrations;
create trigger reg_alert after insert or update on public.registrations
  for each row execute function public.reg_alert();
revoke all on function public.reg_alert() from public, anon, authenticated;
