-- Kitchen Circuit: automatic emails to players (sent with Resend from noreply@thekitchencircuit.ca).
-- Run once in Supabase > SQL Editor. Safe to run again. Uses the same Resend key as the TKC alerts
-- (the 'resend_api_key' secret in Vault), so there is nothing else to set up.
--
--   1. Registration confirmation  -> the player who registers (or joins the waitlist)
--   2. Partner invite             -> the partner email they entered, until the partner accepts
--   3. "Your team is set"         -> both players, when the partner accepts
--
-- Replies go to thekitchencircuit@gmail.com. An email problem never blocks a registration.
-- Turn all three off:  select public.player_mail_switch(false);   back on: select public.player_mail_switch(true);
-- Send yourself a sample of each:  select public.test_player_mail('you@example.com');

create extension if not exists pg_net;

create table if not exists public.player_mail_cfg (id int primary key default 1 check (id = 1), on_ boolean not null default true);
insert into public.player_mail_cfg (id, on_) values (1, true) on conflict (id) do nothing;
alter table public.player_mail_cfg enable row level security;

create or replace function public.pm_esc(t text) returns text language sql immutable as $$
  select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;')
$$;

-- sends one email; never raises
create or replace function public.pm_send(p_to text[], p_subject text, p_html text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare k text; t text[];
begin
  -- sample mode (test_player_mail): everything goes to the tester instead
  if coalesce(current_setting('kc.pm_redirect', true), '') <> '' then
    p_to := array[current_setting('kc.pm_redirect', true)]; p_subject := '[Sample] ' || p_subject;
  elsif not coalesce((select on_ from player_mail_cfg where id = 1), true) then return;
  end if;
  select array_agg(distinct lower(trim(x))) into t from unnest(p_to) x where coalesce(trim(x), '') ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$';
  if t is null or array_length(t, 1) is null then return; end if;
  select decrypted_secret into k from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  if k is null or k = '' then return; end if;
  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object('from', 'The Kitchen Circuit <noreply@thekitchencircuit.ca>', 'reply_to', 'thekitchencircuit@gmail.com',
                               'to', to_jsonb(t), 'subject', p_subject, 'html', p_html));
exception when others then
  raise warning 'player email not sent: %', sqlerrm;
end $$;

-- the frame every email uses
create or replace function public.pm_wrap(p_body text) returns text language sql immutable as $$
  select '<div style="background:#eef2ee;padding:18px 8px;font-family:Arial,Helvetica,sans-serif;color:#1f2a24">'
    || '<div style="max-width:600px;margin:0 auto;background:#ffffff;border-radius:12px;overflow:hidden;font-size:15px;line-height:1.55">'
    || '<div style="background:#0e1612;padding:18px 22px"><span style="color:#c6f135;font-weight:bold;font-size:18px">The Kitchen Circuit</span></div>'
    || '<div style="padding:22px 22px 8px">' || p_body
    || '<p style="margin:16px 0 18px">See you on the courts!<br><strong>George &amp; Vikas</strong></p></div>'
    || '<div style="background:#0e1612;color:#9bb0a4;font-size:12px;text-align:center;padding:11px">'
    || '<a href="https://thekitchencircuit.ca" style="color:#c6f135;text-decoration:none">thekitchencircuit.ca</a> · Questions? Just reply to this email</div>'
    || '</div></div>'
$$;

create or replace function public.pm_button(p_label text) returns text language sql immutable as $$
  select '<div style="text-align:center;margin:20px 0 6px"><a href="https://thekitchencircuit.ca/register" style="display:inline-block;background:#c6f135;color:#0e1612;font-weight:bold;text-decoration:none;padding:12px 26px;border-radius:9px;font-size:16px">'
    || public.pm_esc(p_label) || '</a></div>'
$$;

create or replace function public.pm_num(n numeric) returns text language sql immutable as $$
  select case when n is null then null when n = round(n, 1) then to_char(n, 'FM990.0') else to_char(round(n, 2), 'FM990.00') end
$$;

-- everything the emails need to know about one registration
create or replace function public.pm_facts(r registrations, out ev_name text, out ev_when text, out venue text, out dname text,
  out solo boolean, out rating text, out start_at text, out amt text, out pay_to text, out n1 text, out e1 text, out n2 text, out e2 text)
language plpgsql stable security definer set search_path = public as $$
declare ev events; d jsonb; p text; brd text; cfg jsonb; b int; lo numeric; hi numeric;
begin
  select * into ev from events where id = r.event_id;
  select x into d from jsonb_array_elements(coalesce(ev.divisions, '[]'::jsonb)) x where x ->> 'key' = r.division limit 1;
  ev_name := coalesce(nullif(trim(split_part(coalesce(ev.name, ''), ' · ', 1)), ''), 'Kitchen Circuit Tournament');
  ev_when := case when ev.date is null then null else to_char(ev.date, 'FMDay, Mon FMDD, YYYY') end;
  venue := nullif(trim(substring(coalesce(ev.info, '') from 'Location:[ \t]*([^\n]+)')), '');
  dname := coalesce(d ->> 'name', r.division);
  solo := coalesce(d ->> 'singles', '') = 'true' or dname ~* 'singles';
  lo := nullif(nullif(d ->> 'pmin', ''), '0')::numeric; hi := nullif(nullif(d ->> 'pmax', ''), '0')::numeric;
  rating := case when lo is null and hi is null then null
                 else 'DUPR ' || coalesce(public.pm_num(lo), 'any') || '–' || coalesce(public.pm_num(hi), 'any') end;
  -- price and e-transfer address, read the same way the registration page reads them
  p := coalesce(ev.pay, '');
  amt := case when solo then substring(p from '(?i)singles[^$\n]*\$\s?([0-9]+(?:\.[0-9][0-9])?)')
              else substring(p from '(?i)(?:mixed|doubles)[^$\n]*\$\s?([0-9]+(?:\.[0-9][0-9])?)') end;
  if amt is null and (select count(*) from regexp_matches(p, '\$\s?[0-9]', 'g')) = 1 then
    amt := substring(p from '\$\s?([0-9]+(?:\.[0-9][0-9])?)');
  end if;
  pay_to := substring(p from '[^\s@:,]+@[^\s@:,]+\.[A-Za-z]{2,}');
  -- division start time from the scoreboard's format, if it has one
  begin
    brd := case when ev.date is null then null
                when to_char(ev.date, 'YYYY-MM-DD') = '2026-12-19' then 'meta/format'
                else 'e/' || lower(to_char(ev.date, 'Mon')) || extract(day from ev.date)::int || '/meta/format' end;
    if brd is not null then
      select (data ->> 'j')::jsonb into cfg from docs where path = brd;
      select (x ->> 'begin')::int into b from jsonb_array_elements(coalesce(cfg -> 'divs', '[]'::jsonb)) x where upper(x ->> 'name') = upper(dname) limit 1;
      if coalesce(b, 0) > 0 then start_at := to_char(time '00:00' + b * interval '1 minute', 'FMHH12:MI AM'); end if;
    end if;
  exception when others then start_at := null;
  end;
  select name, email into n1, e1 from players where id = r.p1;
  if r.p2 is not null then select name, email into n2, e2 from players where id = r.p2; end if;
  n2 := coalesce(nullif(n2, ''), nullif(r.partner_name, ''));
  e2 := coalesce(e2, nullif(r.partner_email, ''));
end $$;

create or replace function public.pm_first(n text) returns text language sql immutable as $$
  select coalesce(nullif(split_part(trim(coalesce(n, '')), ' ', 1), ''), 'there')
$$;

create or replace function public.pm_row(k text, v text) returns text language sql immutable as $$
  select '<tr><td style="padding:5px 14px;color:#55625a;width:96px;vertical-align:top">' || k || '</td><td style="padding:5px 14px">' || v || '</td></tr>'
$$;

-- division name for people: 'MD DUPR 9 MONEYBALL' -> 'Men''s Doubles DUPR 9 Moneyball'
create or replace function public.pm_div(n text) returns text language sql immutable as $$
  select regexp_replace(regexp_replace(regexp_replace(replace(replace(initcap(lower(coalesce(n, ''))), '''S', '''s'), 'Dupr', 'DUPR'),
    '^Md\y', 'Men''s Doubles'), '^Wd\y', 'Women''s Doubles'), '^Mxd\y', 'Mixed Doubles')
$$;

-- the partner invite (also used for reminders from the Sign-ups tab)
create or replace function public.pm_invite(r registrations, p_reminder boolean) returns void
language plpgsql security definer set search_path = public as $$
declare f record; wl boolean := r.status = 'waitlist'; body text; dn text; dv jsonb; rules text; signup text;
begin
  f := public.pm_facts(r);
  dn := public.pm_div(f.dname);
  select x into dv from events e, jsonb_array_elements(coalesce(e.divisions, '[]'::jsonb)) x where e.id = r.event_id and x ->> 'key' = r.division limit 1;
  signup := '<a href="https://dashboard.dupr.com/signup" style="color:#2f7a12">dashboard.dupr.com/signup</a>';
  rules := case
    when f.rating is null then 'This division has no DUPR requirement and isn''t reported to DUPR. NR (not rated)? You don''t need a DUPR ID, just give an honest self rating on your profile.'
    -- a rating limit but cash prizes (DUPR 9 Moneyball): not reported, and NR players self rate instead of giving a DUPR ID
    when f.dname ~* 'moneyball' then 'This is a cash prize division and isn''t reported to DUPR.'
      || coalesce(' Max DUPR ' || public.pm_num(nullif(nullif(dv ->> 'pmax', ''), '0')::numeric) || ' per player', '')
      || coalesce(', team total up to ' || public.pm_num(nullif(nullif(dv ->> 'max', ''), '0')::numeric), '') || '.'
      || '</p><p style="margin:10px 0 4px;font-size:14px"><strong>NR (not rated)?</strong> You don''t need a DUPR ID. Tick "I''m NR" on your profile and give an honest <strong>self rating</strong>, which helps us balance the pools. Rated players need to enter their DUPR ID.'
    else 'This division is DUPR rated: ' || public.pm_esc(f.rating) || ' per player. NR (not rated) players are welcome too, but every player in this division needs a DUPR ID. Free account: ' || signup
      || '</p><p style="margin:10px 0 4px;font-size:14px"><strong>Join our DUPR club</strong> before you accept, so your matches can be submitted: <a href="https://dashboard.dupr.com/dashboard/browse/clubs/6791830294" style="color:#2f7a12">The Kitchen Circuit on DUPR</a>' end;
  if not f.solo and r.p2 is null and coalesce(r.partner_email, '') <> '' and lower(r.partner_email) <> lower(coalesce(f.e1, '')) then
    body := '<p style="margin:0 0 12px">Hi ' || public.pm_esc(case when coalesce(r.partner_name, '') <> '' then public.pm_first(r.partner_name) else 'there' end) || ',</p>'
      || '<p style="margin:0 0 14px"><strong>' || public.pm_esc(coalesce(nullif(f.n1, ''), 'A player')) || '</strong> registered you as their partner for <strong>'
      || public.pm_esc(dn) || '</strong> at the ' || public.pm_esc(f.ev_name)
      || coalesce(' on <strong>' || public.pm_esc(f.ev_when) || '</strong>', '') || coalesce(' at ' || public.pm_esc(split_part(f.venue, ',', 1)), '') || '.'
      || case when wl then ' The team is on the <strong>waitlist</strong> for now.' else '' end || '</p>'
      || case when p_reminder then '<p style="margin:0 0 12px"><strong>Your spot isn''t locked in yet.</strong> You still need to accept the invite.</p>' else '' end
      || '<p style="margin:0 0 6px">To lock in your spot:</p><ol style="margin:0 0 14px;padding-left:20px">'
      || '<li>Tap the button below and <strong>sign in with this email address</strong> (' || public.pm_esc(lower(r.partner_email)) || '), using Google or an emailed code.</li>'
      || '<li>Fill in your player profile (name, phone, ' || case when f.rating is not null and f.dname !~* 'moneyball' then 'DUPR ID' else 'and your DUPR ID or a self rating if you''re NR' end || ').</li><li>Tap <strong>Accept</strong> under Team invites.</li></ol>'
      || public.pm_button('Accept invite')
      || case when wl or f.amt is null then '' else '<p style="margin:14px 0 6px;font-size:14px">Your share is <strong>$' || f.amt || '</strong>. Your partner can pay for both of you, or you can e-transfer your own share after accepting.</p>' end
      || '<p style="margin:10px 0 4px;font-size:14px;color:#55625a">' || rules || '</p>'
      || '<p style="margin:12px 0 0;font-size:13px;color:#55625a">Not expecting this? You can ignore it. Nothing happens until you accept.</p>';
    perform public.pm_send(array[r.partner_email], case when p_reminder then 'Reminder: ' else '' end || coalesce(nullif(f.n1, ''), 'A player') || ' registered you for ' || dn
      || coalesce(' · ' || to_char((select date from events where id = r.event_id), 'Dy Mon FMDD'), ''), public.pm_wrap(body));
  end if;
end $$;

-- 1 + 2: a new registration
create or replace function public.pm_on_register(r registrations) returns void
language plpgsql security definer set search_path = public as $$
declare f record; wl boolean := r.status = 'waitlist'; pos int; body text; info text; subj text; ed date; rated boolean; club text; refund text;
begin
  f := public.pm_facts(r);
  select date into ed from events where id = r.event_id;
  rated := f.rating is not null and f.dname !~* 'moneyball';
  if wl then
    select count(*) into pos from registrations x where x.event_id = r.event_id and x.division = r.division and x.status = 'waitlist' and x.created_at <= r.created_at;
  end if;
  info := '<table role="presentation" cellpadding="0" cellspacing="0" style="width:100%;border-collapse:collapse;background:#f6f8f6;border-radius:8px;font-size:14px;margin:0 0 4px">'
    || public.pm_row('Division', '<strong>' || public.pm_esc(f.dname) || '</strong>' || coalesce(' · ' || nullif(public.pm_esc(f.rating), ''), ''))
    || case when f.ev_when is null then '' else public.pm_row('Date', '<strong>' || public.pm_esc(f.ev_when) || '</strong>' || coalesce(' · starts ' || f.start_at, '')) end
    || case when f.venue is null then '' else public.pm_row('Venue', public.pm_esc(f.venue)) end
    || case when f.solo then '' else public.pm_row('Partner', coalesce(nullif(public.pm_esc(f.n2), ''), nullif(public.pm_esc(r.partner_email), ''), 'to be added')
         || case when r.p2 is null then ' · <span style="color:#a15c00;font-weight:bold">invite sent, waiting to accept</span>' else '' end) end
    || case when coalesce(r.team_name, '') = '' then '' else public.pm_row('Team name', public.pm_esc(r.team_name)) end
    || public.pm_row('Status', case when wl then '<strong>Waitlist #' || pos || '</strong>. We''ll let you know if a spot opens.' else 'Pending until payment is received' end)
    || '</table>';
  -- DUPR rated (Advanced) divisions: results only reach DUPR for members of the TKC club
  club := case when rated then '<div style="margin:16px 0 0;padding:14px 16px;border:2px solid #2f7a12;border-radius:10px;background:#eef6ea">'
      || '<div style="font-weight:bold;font-size:16px;margin-bottom:4px">Join our DUPR club</div>'
      || '<div>This division is DUPR rated. To get your matches submitted to DUPR, '
      || case when f.solo then 'you need' else 'you and your partner both need' end
      || ' to be members of <strong>The Kitchen Circuit</strong> club on DUPR. '
      || '<a href="https://dashboard.dupr.com/dashboard/browse/clubs/6791830294" style="color:#2f7a12;font-weight:bold">Open the club on DUPR</a> and tap Join.</div></div>'
    else '' end;
  refund := case when ed is null then 'full refund 14+ days before, 50% at 7–13 days, none within 7 days.'
    else 'full refund until ' || to_char(ed - 14, 'Dy, Mon FMDD') || ', 50% until ' || to_char(ed - 7, 'Dy, Mon FMDD') || ', no refund after that.' end;

  body := '<p style="margin:0 0 12px">Hi ' || public.pm_esc(public.pm_first(f.n1)) || ',</p>'
    || '<p style="margin:0 0 14px">' || case when wl then 'You''re on the <strong>waitlist</strong> for ' else 'You''re registered for ' end
    || '<strong>' || public.pm_esc(public.pm_div(f.dname)) || '</strong> at the Kitchen Circuit tournament'
    || coalesce(' on <strong>' || public.pm_esc(f.ev_when) || '</strong>', '')
    || coalesce(' at ' || public.pm_esc(nullif(trim(split_part(f.venue, ',', 1)), '')), '') || '. Here are your details:</p>' || info
    || case when wl then '<p style="margin:14px 0 0">Please don''t send payment yet. If a spot opens up, we''ll get in touch and you can e-transfer then.</p>'
       else '<div style="margin:16px 0 0;padding:14px 16px;border:2px solid #8fb51c;border-radius:10px;background:#f7fbe9">'
         || '<div style="font-weight:bold;font-size:16px;margin-bottom:4px">E-transfer' || coalesce(' $' || f.amt || ' per player', '') || '</div>'
         || '<div>Send to <strong>' || coalesce(public.pm_esc(f.pay_to), 'the address on the registration page') || '</strong> with your team name or both names in the message. '
         || 'Your exact total, including the multi-event discount or paying for your partner, is on the registration page. Tap <strong>"I''ve sent my e-transfer"</strong> there once it''s sent.</div></div>' end
    || club
    || '<p style="margin:16px 0 0;font-size:14px">Check-in times will be posted 2 weeks before the event.</p>'
    || public.pm_button('View my registration')
    || '<p style="margin:16px 0 0;font-size:12px;color:#55625a"><strong>Refunds:</strong> ' || refund || ' '
    || '100% refund if a division is cancelled for low registration.</p>';
  subj := case when wl then 'You''re on the waitlist: ' else 'You''re registered: ' end || f.dname || coalesce(' · ' || to_char(ed, 'Dy Mon FMDD'), '');
  perform public.pm_send(array[f.e1], subj, public.pm_wrap(body));

  perform public.pm_invite(r, false);
end $$;

-- 3: the partner accepted
create or replace function public.pm_on_accept(r registrations) returns void
language plpgsql security definer set search_path = public as $$
declare f record; body text;
begin
  f := public.pm_facts(r);
  body := '<p style="margin:0 0 12px">Hi ' || public.pm_esc(public.pm_first(f.n1)) || ' &amp; ' || public.pm_esc(public.pm_first(f.n2)) || ',</p>'
    || '<p style="margin:0 0 14px"><strong>' || public.pm_esc(public.pm_first(f.n2)) || ' accepted the invite</strong>, so your team is set for <strong>'
    || public.pm_esc(f.dname) || '</strong>' || coalesce(' on <strong>' || public.pm_esc(f.ev_when) || '</strong>', '') || coalesce(' at ' || public.pm_esc(split_part(f.venue, ',', 1)), '') || '.'
    || coalesce(' Play starts at ' || f.start_at || '.', '') || '</p>'
    || case when r.status = 'waitlist' then '<p style="margin:0 0 12px">You''re on the <strong>waitlist</strong> for now. Please don''t send payment yet. We''ll get in touch if a spot opens.</p>'
       when r.paid then '<p style="margin:0 0 12px">Your payment is in. You''re all set.</p>'
       else '<p style="margin:0 0 12px">E-transfer' || coalesce(' <strong>$' || f.amt || ' per player</strong>', '') || ' to <strong>'
         || coalesce(public.pm_esc(f.pay_to), 'the address on the registration page') || '</strong>. One of you can pay for both. Your spot is confirmed once payment is in, '
         || 'and the registration page shows your exact total.</p>' end
    || '<p style="margin:0 0 0;font-size:14px">Check-in times will be posted 2 weeks before the event. Turn on match alerts on the scoreboard so your phone tells you when you''re up.</p>'
    || public.pm_button('View my registration');
  perform public.pm_send(array[f.e1, f.e2], 'Your team is set: ' || f.dname || coalesce(' · ' || to_char((select date from events where id = r.event_id), 'Dy Mon FMDD'), ''), public.pm_wrap(body));
end $$;

create or replace function public.player_mail() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' and new.status in ('pending', 'confirmed', 'waitlist') then
    perform public.pm_on_register(new);
  elsif tg_op = 'UPDATE' and old.p2 is null and new.p2 is not null and new.status <> 'withdrawn' then
    perform public.pm_on_accept(new);
  end if;
  return new;
exception when others then
  raise warning 'player email skipped: %', sqlerrm;
  return new;
end $$;

drop trigger if exists player_mail on public.registrations;
create trigger player_mail after insert or update on public.registrations
  for each row execute function public.player_mail();

create or replace function public.player_mail_switch(p_on boolean) returns text
language sql security definer set search_path = public as $$
  update player_mail_cfg set on_ = p_on where id = 1;
  select case when p_on then 'Player emails are ON' else 'Player emails are OFF' end;
$$;

-- sends a sample of all three emails to one address, using the newest real registration as the example
create or replace function public.test_player_mail(p_to text) returns text
language plpgsql security definer set search_path = public as $$
declare r registrations; real_p2 uuid;
begin
  if not exists (select 1 from vault.decrypted_secrets where name = 'resend_api_key') then return 'No Resend key saved in Vault yet.'; end if;
  select * into r from registrations x where x.status <> 'withdrawn' and x.division !~* 'singles' order by x.created_at desc limit 1;
  if not found then select * into r from registrations x where x.status <> 'withdrawn' order by x.created_at desc limit 1; end if;
  if not found then return 'No registrations to use as a sample yet.'; end if;
  perform set_config('kc.pm_redirect', p_to, true);
  real_p2 := r.p2;
  r.p2 := null; if coalesce(r.partner_email, '') = '' then r.partner_email := 'partner@example.com'; end if;
  perform public.pm_on_register(r);
  r.p2 := coalesce(real_p2, r.p1);
  perform public.pm_on_accept(r);
  perform set_config('kc.pm_redirect', '', true);
  return 'Samples sent to ' || p_to || ' (confirmation, partner invite, team set). Check your inbox and spam in a minute.';
end $$;

-- reminders the scorekeepers send from the Sign-ups tab: 'invite' (partner hasn't accepted) or 'waiver' (a player hasn't accepted the waiver)
create table if not exists public.remind_log (reg_id uuid not null, kind text not null, sent_at timestamptz not null default now(), sent_to text not null default '');
alter table public.remind_log enable row level security;

create or replace function public.admin_remind(p_id uuid, p_kind text) returns text
language plpgsql security definer set search_path = public as $$
declare r registrations; f record; last timestamptz; who text[] := '{}'; names text[] := '{}'; w1 timestamptz; w2 timestamptz; body text;
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  select * into r from registrations where id = p_id;
  if not found or r.status = 'withdrawn' then raise exception 'Team not found'; end if;
  select max(sent_at) into last from remind_log where reg_id = p_id and kind = p_kind;
  if last > now() - interval '10 minutes' then return 'Already sent ' || greatest(1, extract(epoch from now() - last)::int / 60) || ' min ago. Try again later.'; end if;
  f := public.pm_facts(r);

  if p_kind = 'invite' then
    if f.solo or r.p2 is not null or coalesce(r.partner_email, '') = '' then return 'The partner has already accepted.'; end if;
    perform public.pm_invite(r, true);
    who := array[lower(r.partner_email)];

  elsif p_kind = 'waiver' then
    select waiver_at into w1 from players where id = r.p1;
    if r.p2 is not null then select waiver_at into w2 from players where id = r.p2; end if;
    if w1 is null and f.e1 is not null then who := who || f.e1; names := names || public.pm_first(f.n1); end if;
    if r.p2 is not null and w2 is null and f.e2 is not null then who := who || f.e2; names := names || public.pm_first(f.n2); end if;
    if array_length(who, 1) is null then return 'Everyone on this team has accepted the waiver.'; end if;
    body := '<p style="margin:0 0 12px">Hi ' || public.pm_esc(array_to_string(names, ' & ')) || ',</p>'
      || '<p style="margin:0 0 14px">You''re registered for <strong>' || public.pm_esc(f.dname) || '</strong>'
      || coalesce(' on <strong>' || public.pm_esc(f.ev_when) || '</strong>', '') || ', but we don''t have your <strong>waiver</strong> yet. Every player needs to accept it before they play.</p>'
      || '<ol style="margin:0 0 14px;padding-left:20px"><li>Tap the button below and sign in with this email address.</li>'
      || '<li>Under <strong>My divisions</strong>, tick the box and tap <strong>Accept waiver</strong>.</li></ol>'
      || public.pm_button('Accept the waiver')
      || '<p style="margin:12px 0 0;font-size:13px;color:#55625a">It takes 10 seconds and only needs doing once.</p>';
    perform public.pm_send(who, 'Reminder: please accept the waiver for ' || f.dname, public.pm_wrap(body));
  else
    raise exception 'Unknown reminder';
  end if;

  insert into remind_log (reg_id, kind, sent_to) values (p_id, p_kind, array_to_string(who, ', '));
  return 'Reminder emailed to ' || array_to_string(who, ', ') || '.';
end $$;

revoke all on function public.admin_remind(uuid, text) from public, anon;
grant execute on function public.admin_remind(uuid, text) to authenticated;
revoke all on function public.pm_invite(registrations, boolean) from public, anon, authenticated;

revoke all on function public.pm_send(text[], text, text) from public, anon, authenticated;
revoke all on function public.player_mail() from public, anon, authenticated;
revoke all on function public.player_mail_switch(boolean) from public, anon, authenticated;
revoke all on function public.test_player_mail(text) from public, anon, authenticated;
revoke all on function public.pm_on_register(registrations) from public, anon, authenticated;
revoke all on function public.pm_on_accept(registrations) from public, anon, authenticated;
revoke all on function public.pm_facts(registrations) from public, anon, authenticated;
