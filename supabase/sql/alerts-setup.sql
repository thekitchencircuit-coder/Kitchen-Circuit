-- Kitchen Circuit: email alerts for registrations (sent with Resend).
-- Note: extras-setup.sql includes an updated version of these alerts. If you run that one, you do not need to re-run this file.
--
-- Before running this, do these two things once:
--   1. In Supabase: Database > Extensions, search "pg_net" and turn it on.
--   2. In Supabase: SQL Editor, run this one line with YOUR Resend API key pasted in (keep the quotes):
--        select vault.create_secret('re_PASTE_YOUR_KEY_HERE', 'resend_api_key');
--      Don't share the key anywhere else. To replace it later:
--        select vault.update_secret((select id from vault.secrets where name = 'resend_api_key'), 're_NEW_KEY');
--
-- Then run this whole file. Safe to run again.
-- Test it with:   select public.test_reg_alert();
--
-- Alerts go to the address below. Without your own domain in Resend, this must be the email you signed up to Resend with.

create extension if not exists pg_net;

create or replace function public.reg_alert_to() returns text language sql immutable as $$ select 'thekitchencircuit@gmail.com'::text $$;

create or replace function public.reg_alert_esc(t text) returns text language sql immutable as $$
  select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;')
$$;

-- sends one email; never raises, so a registration is never blocked by an email problem
create or replace function public.reg_alert_send(p_subject text, p_html text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare k text;
begin
  select decrypted_secret into k from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  if k is null or k = '' then return; end if;
  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Authorization', 'Bearer ' || k, 'Content-Type', 'application/json'),
    body := jsonb_build_object('from', 'Kitchen Circuit <onboarding@resend.dev>', 'to', jsonb_build_array(public.reg_alert_to()),
                               'subject', p_subject, 'html', p_html));
exception when others then
  raise warning 'reg alert not sent: %', sqlerrm;
end $$;

create or replace function public.reg_alert() returns trigger
language plpgsql security definer set search_path = public as $$
declare ev events; kind text; dname text; cap int := 0; act int := 0; wl int := 0; npaid int := 0;
        n1 text; n2 text; ph1 text; ph2 text; board text; subj text; html text; e text;
begin
  if tg_op = 'INSERT' then
    kind := case when new.status = 'waitlist' then 'Waitlist sign-up' else 'New sign-up' end;
  elsif old.status = 'waitlist' and new.status in ('pending', 'confirmed') then kind := 'Moved up from waitlist';
  elsif new.status = 'withdrawn' and old.status <> 'withdrawn' then kind := 'Withdrawn';
  else return new; -- partner accepted / says payment sent: no email (shown in the Sign-ups tab; changed Dec 24, 2026)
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

-- run  select public.test_reg_alert();  to send yourself a test email
create or replace function public.test_reg_alert() returns text
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from vault.decrypted_secrets where name = 'resend_api_key') then
    return 'No Resend key saved yet. Run the vault.create_secret line at the top of this file first.';
  end if;
  perform public.reg_alert_send('Test: Kitchen Circuit sign-up alerts are on',
    '<div style="font-family:Arial,sans-serif"><h2>Alerts are working</h2><p>You''ll get an email like this whenever someone registers, joins a waitlist, moves up from a waitlist, has a partner accept, or withdraws.</p></div>');
  return 'Test email sent to ' || public.reg_alert_to() || '. Check your inbox (and spam) in a minute.';
end $$;

revoke all on function public.reg_alert_send(text, text) from public, anon, authenticated;
revoke all on function public.test_reg_alert() from public, anon, authenticated;
revoke all on function public.reg_alert() from public, anon, authenticated;
