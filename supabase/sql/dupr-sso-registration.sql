-- Login with DUPR at registration (DUPR Partner API requirement).
-- Mode switch: app_settings 'dupr_sso' = 'off' (old DUPR ID field) or 'on' (Login with DUPR required).
-- A player who has connected DUPR (a dupr_links row) is always checked the new way, so test accounts
-- can be tested on the live page while the switch is still off.

create table if not exists app_settings (key text primary key, value text not null, updated_at timestamptz not null default now());
alter table app_settings enable row level security;
insert into app_settings (key, value) values ('dupr_sso', 'off') on conflict (key) do nothing;
grant select, insert, update, delete on app_settings to service_role;

alter table dupr_links add column if not exists needs_reconnect boolean not null default false;

create or replace function public.dupr_mode() returns text language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_settings where key = 'dupr_sso'), 'off')
$$;
grant execute on function public.dupr_mode() to anon, authenticated;

-- true when a DUPR entitlements reply (from /subscription/active) has an active tournaments entitlement k
create or replace function public.dupr_has(ent jsonb, k text) returns boolean language sql immutable as $$
  select exists (select 1 from jsonb_array_elements(coalesce(ent -> 'subscriptions', '[]'::jsonb)) s
                 where lower(coalesce(s ->> 'status', 'active')) = 'active'
                   and coalesce(s -> 'entitlements' -> 'tournaments', '[]'::jsonb) ? k)
$$;

-- The player's own DUPR connection, without tokens (for the profile).
create or replace function public.my_dupr() returns table (dupr_id text, doubles numeric, singles numeric, basic boolean, premium boolean, needs_reconnect boolean, checked_at timestamptz)
language sql stable security definer set search_path = public as $$
  select l.dupr_id, l.doubles, l.singles, dupr_has(l.entitlements, 'BASIC_L1'),
         dupr_has(l.entitlements, 'BASIC_L1') and dupr_has(l.entitlements, 'PREMIUM_L1'), l.needs_reconnect, l.entitlements_at
  from dupr_links l where l.player_id = auth.uid()
$$;
grant execute on function public.my_dupr() to authenticated;

-- Sign-up rule: null = OK, otherwise the message to show.
create or replace function public.dupr_problem(me players, dv jsonb, ev events) returns text
language plpgsql stable security definer set search_path = public as $$
declare l dupr_links; rated boolean := coalesce(dv ->> 'name', '') ~* 'advanced';
begin
  select * into l from dupr_links where player_id = me.id;
  if l.player_id is not null then
    if l.needs_reconnect then return 'Your DUPR connection has expired. Tap Edit profile, then Reconnect DUPR.'; end if;
    if l.entitlements_at is null or l.entitlements_at < now() - interval '24 hours' then
      return 'We need to re-check your DUPR account. Reload this page and try again.'; end if;
    if not dupr_has(l.entitlements, 'BASIC_L1') then
      return 'Your DUPR account is restricted, so it can''t be used to register. Please contact DUPR support.'; end if;
    if coalesce(ev.dupr_plus, false) and not dupr_has(l.entitlements, 'PREMIUM_L1') then
      return 'This is a DUPR+ members only event. Your DUPR account needs an active DUPR+ subscription.'; end if;
    return null;
  end if;
  if coalesce(ev.dupr_plus, false) then
    return 'This is a DUPR+ members only event. Tap Edit profile and connect a DUPR account with DUPR+ first.'; end if;
  if dupr_mode() = 'on' then
    if rated then return 'Advanced divisions are DUPR rated. Tap Edit profile and connect your DUPR account first.'; end if;
    if not coalesce(me.nr_d, true) or not coalesce(me.nr_s, true) then
      return 'You have a DUPR rating, so please connect your DUPR account first (Edit profile, then Connect with DUPR).'; end if;
    return null;
  end if;
  return dupr_id_problem(me, dv);
end $$;

-- register_team / accept_invite now use dupr_problem (same bodies otherwise).
do $mig$
declare src text;
begin
  select pg_get_functiondef('public.register_team(text,text,text,text,text)'::regprocedure) into src;
  if position('dupr_problem(' in src) = 0 then
    src := replace(src, 'if dupr_id_problem(me, dv) is not null then raise exception ''%'', dupr_id_problem(me, dv); end if;',
                        'if dupr_problem(me, dv, ev) is not null then raise exception ''%'', dupr_problem(me, dv, ev); end if;');
    execute src;
  end if;
  select pg_get_functiondef('public.accept_invite(uuid)'::regprocedure) into src;
  if position('dupr_problem(' in src) = 0 then
    src := replace(src, 'declare r registrations; me players; dv jsonb;', 'declare r registrations; me players; dv jsonb; ev events;');
    src := replace(src, 'if dupr_id_problem(me, dv) is not null then raise exception ''%'', dupr_id_problem(me, dv); end if;',
                        'select * into ev from events where id = r.event_id;
  if dupr_problem(me, dv, ev) is not null then raise exception ''%'', dupr_problem(me, dv, ev); end if;');
    execute src;
  end if;
end $mig$;
