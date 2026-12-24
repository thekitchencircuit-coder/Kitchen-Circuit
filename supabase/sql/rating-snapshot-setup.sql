-- Rating snapshot: record each player's DUPR rating when they register, log every later
-- change to their profile rating, and give organizers the highest rating since sign-up.
-- Rule (Dec 24, 2026): eligibility uses the HIGHEST rating between registration and the event.
-- A rating that drops below the division minimum is fine; the player keeps their spot.
-- Deployed Dec 24, 2026. Only adds things (no drops), so it is safe to run more than once.

-- 1. Log of profile rating changes. RLS on with no policies: only security definer code reads it.
create table if not exists public.rating_log(
  id bigserial primary key,
  player_id uuid not null references public.players(id) on delete cascade,
  dupr_id text, d numeric, s numeric, nr_d boolean, nr_s boolean, self_d numeric, self_s numeric,
  at timestamptz not null default now());
create index if not exists rating_log_player on public.rating_log(player_id, at);
alter table public.rating_log enable row level security;
alter table public.registrations add column if not exists p1_snap jsonb, add column if not exists p2_snap jsonb;

create or replace function public.rating_log_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' or new.dupr_rating is distinct from old.dupr_rating or new.dupr_singles is distinct from old.dupr_singles
     or new.dupr_id is distinct from old.dupr_id or new.nr_d is distinct from old.nr_d or new.nr_s is distinct from old.nr_s
     or new.self_d is distinct from old.self_d or new.self_s is distinct from old.self_s then
    insert into rating_log(player_id, dupr_id, d, s, nr_d, nr_s, self_d, self_s)
    values (new.id, new.dupr_id, new.dupr_rating, new.dupr_singles, new.nr_d, new.nr_s, new.self_d, new.self_s);
  end if;
  return new;
end $$;
create or replace trigger rating_log after insert or update on public.players for each row execute function public.rating_log_trg();

-- 2. Snapshot on the registration (captain at sign-up, partner when they accept); clients can't edit it
create or replace function public.rating_snap(p uuid) returns jsonb
language sql stable set search_path = public as $$
  select jsonb_build_object('dupr_id', dupr_id, 'd', dupr_rating, 's', dupr_singles, 'nr_d', nr_d, 'nr_s', nr_s,
    'self_d', self_d, 'self_s', self_s, 'at', now()) from players where id = p $$;

create or replace function public.rating_snap_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    if new.p1 is not null then new.p1_snap := public.rating_snap(new.p1); end if;
    if new.p2 is not null then new.p2_snap := public.rating_snap(new.p2); end if;
  else
    new.p1_snap := old.p1_snap;
    if new.p1 is distinct from old.p1 and new.p1 is not null then new.p1_snap := public.rating_snap(new.p1); end if;
    if new.p2 is distinct from old.p2 then new.p2_snap := case when new.p2 is null then null else public.rating_snap(new.p2) end;
    else new.p2_snap := old.p2_snap; end if;
  end if;
  return new;
end $$;
create or replace trigger rating_snap before insert or update on public.registrations for each row execute function public.rating_snap_trg();

-- 3. Seed the log with everyone's current rating (registrations made before this use it as their snapshot, marked backfill)
insert into public.rating_log(player_id, dupr_id, d, s, nr_d, nr_s, self_d, self_s)
  select p.id, p.dupr_id, p.dupr_rating, p.dupr_singles, p.nr_d, p.nr_s, p.self_d, p.self_s from public.players p
  where not exists (select 1 from public.rating_log l where l.player_id = p.id);

-- 4. Highest DUPR rating (doubles 'd' or singles 's') since a time
create or replace function public.rating_peak(p uuid, since timestamptz, kind text) returns numeric
language sql stable set search_path = public as $$
  select max(v) from (
    select case when kind = 's' then l.s else l.d end v from rating_log l where l.player_id = p and l.at >= coalesce(since, '-infinity')
    union all select case when kind = 's' then dupr_singles else dupr_rating end from players where id = p) x $$;

-- 5. Sign-ups list with snapshots and peaks (the Sign-ups tab calls this, falling back to admin_regs)
CREATE OR REPLACE FUNCTION public.admin_regs2(p_event text)
 RETURNS TABLE(id uuid, division text, status text, paid boolean, team_name text, slot text, note text, created_at timestamp with time zone, p1_name text, p1_email text, p1_phone text, p1_dupr text, p1_rating numeric, p2_name text, p2_email text, p2_phone text, p2_dupr text, p2_rating numeric, partner_email text, partner_name text, p1_singles numeric, p2_singles numeric, p1_nr_d boolean, p1_self_d numeric, p1_nr_s boolean, p1_self_s numeric, p2_nr_d boolean, p2_self_d numeric, p2_nr_s boolean, p2_self_s numeric, pay_sent_at timestamp with time zone, p1_waiver timestamp with time zone, p2_waiver timestamp with time zone, pays_both_name text, p1_n integer, p2_n integer, p1_snap jsonb, p2_snap jsonb, p1_peak_d numeric, p1_peak_s numeric, p2_peak_d numeric, p2_peak_s numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  return query
  with rp as (select * from public.reg_people()),
  base as (select r.*,
     coalesce(r.p1_snap, (select jsonb_build_object('dupr_id',l.dupr_id,'d',l.d,'s',l.s,'nr_d',l.nr_d,'nr_s',l.nr_s,'self_d',l.self_d,'self_s',l.self_s,'at',l.at,'backfill',true) from rating_log l where l.player_id=r.p1 order by l.at limit 1)) s1,
     case when r.p2 is null then null else coalesce(r.p2_snap, (select jsonb_build_object('dupr_id',l.dupr_id,'d',l.d,'s',l.s,'nr_d',l.nr_d,'nr_s',l.nr_s,'self_d',l.self_d,'self_s',l.self_s,'at',l.at,'backfill',true) from rating_log l where l.player_id=r.p2 order by l.at limit 1)) end s2
   from registrations r where r.event_id = p_event)
  select r.id, r.division, r.status, r.paid, r.team_name, r.slot, r.note, r.created_at,
    a.name, a.email, a.phone, a.dupr_id, a.dupr_rating, b.name, b.email, b.phone, b.dupr_id, b.dupr_rating, r.partner_email, r.partner_name,
    a.dupr_singles, b.dupr_singles,
    a.nr_d, a.self_d, a.nr_s, a.self_s, b.nr_d, b.self_d, b.nr_s, b.self_s,
    r.pay_sent_at, a.waiver_at, b.waiver_at, (select c.name from players c where c.id = r.pays_both),
    (select m.n from rp m where m.reg_id = r.id and m.pkey = r.p1::text limit 1),
    (select m.n from rp m where m.reg_id = r.id and m.pkey = r.p2::text limit 1),
    r.s1, r.s2,
    public.rating_peak(r.p1, (r.s1->>'at')::timestamptz, 'd'), public.rating_peak(r.p1, (r.s1->>'at')::timestamptz, 's'),
    case when r.p2 is null then null else public.rating_peak(r.p2, (r.s2->>'at')::timestamptz, 'd') end,
    case when r.p2 is null then null else public.rating_peak(r.p2, (r.s2->>'at')::timestamptz, 's') end
  from base r join players a on a.id = r.p1 left join players b on b.id = r.p2
  order by r.division, r.created_at;
end $function$;
