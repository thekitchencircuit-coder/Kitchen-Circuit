-- Kitchen Circuit: teams go onto the scoreboard roster as soon as they sign up.
-- Picks an empty spot in the team's division, in the pool with the fewest teams. Never overwrites a filled spot.
-- Withdrawing or changing division frees the old spot, and a team moved up from the waitlist gets a spot too.
-- An invited partner's name is added once they accept. From the day of the event on, the roster is left to the scorekeepers.
-- Run once in Supabase > SQL Editor. Safe to run again.

-- spot codes of one division, in order (same lettering as the scoreboard)
create or replace function public.roster_codes(p_fmt jsonb, p_div text)
returns text[] language plpgsql immutable set search_path = public as $$
declare d jsonb; pi int := 0; p int; k int; pools int; size int; sh int; out text[] := '{}';
begin
  for d in select x from jsonb_array_elements(p_fmt -> 'divs') with ordinality t(x, o) order by o loop
    pools := (d ->> 'pools')::int; size := (d ->> 'size')::int;
    sh := greatest(0, least(coalesce((d ->> 'short')::int, 0), pools));
    if lower(trim(d ->> 'name')) = lower(trim(p_div)) then
      for p in 0 .. pools - 1 loop
        for k in 1 .. size - (case when sh > 0 and p >= pools - sh then 1 else 0 end) loop
          out := out || (chr(65 + pi + p) || k);
        end loop;
      end loop;
      return out;
    end if;
    pi := pi + pools;
  end loop;
  return out;
end $$;

-- p_do: 'put' (returns the spot, or null if none), 'clear', or 'names' (refresh the partner's name)
create or replace function public.roster_sync(r registrations, p_do text)
returns text language plpgsql security definer set search_path = public as $$
declare ev events; base text; fmt jsonb; codes text[]; nd jsonb; pd jsonb; n1 text; n2 text; ph text; c text; hit text;
begin
  select * into ev from events where id = r.event_id;
  if ev.date is null or ev.status = 'draft' or ev.date <= (now() at time zone 'America/Vancouver')::date then return r.slot; end if;
  base := 'e/' || lower(to_char(ev.date, 'Mon')) || extract(day from ev.date)::int || '/';
  perform pg_advisory_xact_lock(hashtext('roster/' || base));
  select (data ->> 'j')::jsonb into fmt from docs where path = base || 'meta/format';
  if fmt is null then return r.slot; end if;
  select roster_codes(fmt, d ->> 'name') into codes from jsonb_array_elements(ev.divisions) d where d ->> 'key' = r.division limit 1;
  if coalesce(array_length(codes, 1), 0) = 0 then return r.slot; end if;
  select data into nd from docs where path = base || 'meta/names' for update;
  select data into pd from private_docs where path = base || 'private/phones' for update;
  nd := '{"n":{},"pl":{},"tn":{},"blank":false}'::jsonb || coalesce(nd, '{}'::jsonb);
  pd := '{"p":{}}'::jsonb || coalesce(pd, '{}'::jsonb);
  select name, phone into n1, ph from players where id = r.p1;
  select name, concat_ws(', ', nullif(ph, ''), nullif(phone, '')) into n2, ph from players where id = r.p2;
  if r.p2 is null then n2 := ''; select phone into ph from players where id = r.p1; end if;

  -- where this team is now: its saved spot, or wherever a scorekeeper moved it within the division
  select x into hit from unnest(codes) with ordinality t(x, o)
    where nd #>> array['pl', x, '0'] = n1 order by (x = r.slot) desc nulls last, o limit 1;

  if p_do = 'clear' then
    if hit is not null then
      nd := nd #- array['pl', hit] #- array['tn', hit] #- array['n', hit]; pd := pd #- array['p', hit];
    end if;
    c := null;
  elsif p_do = 'names' then
    if hit is null then return r.slot; end if;
    nd := jsonb_set(nd, array['pl', hit], jsonb_build_array(n1, coalesce(n2, ''))) #- array['n', hit];
    c := r.slot;
  else
    c := hit;
    if c is null then
      with s as (select x, o, left(x, 1) pool,
                   coalesce(nd #>> array['pl', x, '0'], '') = '' and coalesce(nd #>> array['pl', x, '1'], '') = ''
                   and coalesce(nd #>> array['n', x], '') = '' and coalesce(nd #>> array['tn', x], '') = '' as free
                 from unnest(codes) with ordinality t(x, o)),
           w as (select s.*, count(*) filter (where not free) over (partition by pool) used from s)
      select x into c from w where free order by used, o limit 1;
      if c is null then return null; end if;
      nd := jsonb_set(nd, array['pl', c], jsonb_build_array(n1, coalesce(n2, '')));
      if coalesce(r.team_name, '') <> '' then nd := jsonb_set(nd, array['tn', c], to_jsonb(r.team_name)); end if;
    end if;
  end if;
  if p_do in ('put', 'names') and coalesce(ph, '') <> '' then pd := jsonb_set(pd, array['p', coalesce(hit, c)], to_jsonb(ph)); end if;

  insert into docs (path, data, updated_at) values (base || 'meta/names', nd, now())
    on conflict (path) do update set data = excluded.data, updated_at = now();
  insert into private_docs (path, data, updated_at) values (base || 'private/phones', pd, now())
    on conflict (path) do update set data = excluded.data, updated_at = now();
  return c;
end $$;

create or replace function public.roster_auto()
returns trigger language plpgsql security definer set search_path = public as $$
declare was boolean := false; isnow boolean := new.status in ('pending', 'confirmed'); moved boolean := false; s text := new.slot;
begin
  if tg_op = 'UPDATE' then
    was := old.status in ('pending', 'confirmed'); moved := new.division <> old.division;
    if was and (not isnow or moved) then 
      s := roster_sync(old, 'clear');
      if s is null then new.slot := null; end if;
    end if;
    if was and isnow and not moved and (new.p2 is distinct from old.p2 or new.partner_name is distinct from old.partner_name) then
      perform roster_sync(new, 'names');
    end if;
  end if;
  if isnow and (not was or moved) then new.slot := roster_sync(new, 'put'); end if;
  return new;
exception when others then
  raise warning 'auto roster skipped: %', sqlerrm;  -- a roster problem must never block a sign-up
  return new;
end $$;

drop trigger if exists roster_auto on public.registrations;
create trigger roster_auto before insert or update on public.registrations for each row execute function public.roster_auto();

revoke all on function public.roster_codes(jsonb, text) from public, anon, authenticated;
revoke all on function public.roster_sync(registrations, text) from public, anon, authenticated;
revoke all on function public.roster_auto() from public, anon, authenticated;

-- players' emails and organizer alerts: payment is no longer marked on the site
do $$
declare f text;
begin
  f := pg_get_functiondef('public.pm_on_register'::regproc);
  execute replace(f, 'Pending until payment is received', 'You''''re on the roster. Please send your payment to keep your spot.');
  f := pg_get_functiondef('public.pm_on_accept'::regproc);
  execute replace(f, 'Your spot is confirmed once payment is in, ', 'You''''re on the roster. Please send your payment to keep your spot, ');
  f := pg_get_functiondef('public.reg_alert'::regproc);
  f := replace(f, '<b>Check your e-transfers,</b> then mark them paid on the Sign-ups tab.', '<b>Check that the e-transfer arrived.</b>');
  execute replace(f, ''' registered · '' || npaid || '' paid''', ''' registered''');
end $$;

-- place everyone who already signed up and has no spot yet, in sign-up order
do $$
declare r registrations; s text;
begin
  for r in select * from registrations where status in ('pending', 'confirmed') and slot is null order by created_at loop
    s := roster_sync(r, 'put');
    if s is not null then update registrations set slot = s where id = r.id; end if;
  end loop;
end $$;
