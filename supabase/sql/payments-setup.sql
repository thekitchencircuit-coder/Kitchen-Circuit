-- Kitchen Circuit: multi-event discount totals and "I'm paying for my partner".
-- Run once in Supabase > SQL Editor, after extras-setup.sql. Safe to run again.

-- who pays both players' fees for a team (null = each player pays their own)
alter table public.registrations add column if not exists pays_both uuid;

-- a player ticks / unticks "I'm paying for my partner too"
create or replace function public.set_pays_both(p_id uuid, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_on then
    update registrations set pays_both = auth.uid(), updated_at = now()
     where id = p_id and (p1 = auth.uid() or p2 = auth.uid()) and status <> 'withdrawn';
  else
    update registrations set pays_both = null, updated_at = now()
     where id = p_id and pays_both = auth.uid();
    if not found then raise exception 'Only the player who said they''d pay for both can change this.'; end if;
    return;
  end if;
  if not found then raise exception 'Team not found.'; end if;
end $$;
revoke all on function public.set_pays_both(uuid, boolean) from public;
grant execute on function public.set_pays_both(uuid, boolean) to authenticated;

-- every active (registered or confirmed) spot, one row per person, numbered by sign-up time
create or replace function public.reg_people() returns table (reg_id uuid, pkey text, n int, rk int)
language sql stable security definer set search_path = public as $$
  with a as (
    select r.id, r.created_at, r.p1::text as pkey from registrations r where r.status in ('pending','confirmed')
    union all
    select r.id, r.created_at, r.p2::text from registrations r where r.p2 is not null and r.status in ('pending','confirmed')
    union all
    select r.id, r.created_at, coalesce((select p.id::text from players p where lower(p.email) = lower(r.partner_email) limit 1), lower(r.partner_email))
      from registrations r where r.p2 is null and coalesce(r.partner_email, '') <> '' and r.status in ('pending','confirmed')
  )
  select id, pkey, (count(*) over (partition by pkey))::int, (row_number() over (partition by pkey order by created_at, id))::int from a;
$$;
revoke all on function public.reg_people() from public, anon, authenticated;

-- the signed-in player's teams and invites, with what each person owes counted for discounts
drop function if exists public.my_regs();
create function public.my_regs()
returns table (id uuid, event_id text, division text, status text, paid boolean, team_name text, role text,
               partner_name text, partner_email text, partner_dupr text, p1_name text, accepted boolean, created_at timestamptz,
               pay_sent_at timestamptz, pays_both uuid, me uuid, my_n int, my_rk int, partner_n int, partner_rk int)
language sql stable security definer set search_path = public as $$
  with rp as (select * from public.reg_people()),
  base as (
    select r.*, a.name as a_name, a.email as a_email, a.dupr_id as a_dupr, b.name as b_name, b.dupr_id as b_dupr,
      case when r.p1 = auth.uid() then coalesce(r.p2::text, (select p.id::text from players p where lower(p.email) = lower(r.partner_email) limit 1), lower(r.partner_email))
           else r.p1::text end as partner_key
    from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
    where (r.p1 = auth.uid() or r.p2 = auth.uid() or (lower(r.partner_email) = public.my_email() and r.p2 is null))
      and r.status <> 'withdrawn')
  select x.id, x.event_id, x.division, x.status, x.paid, x.team_name,
    case when x.p1 = auth.uid() then 'captain' when x.p2 = auth.uid() then 'partner' else 'invite' end,
    case when x.p1 = auth.uid() then coalesce(x.b_name, x.partner_name) else x.a_name end,
    case when x.p1 = auth.uid() then x.partner_email else x.a_email end,
    case when x.p1 = auth.uid() then coalesce(x.b_dupr, '') else x.a_dupr end,
    x.a_name, x.p2 is not null, x.created_at, x.pay_sent_at, x.pays_both, auth.uid(),
    (select m.n from rp m where m.reg_id = x.id and m.pkey = auth.uid()::text limit 1),
    (select m.rk from rp m where m.reg_id = x.id and m.pkey = auth.uid()::text limit 1),
    (select m.n from rp m where m.reg_id = x.id and m.pkey = x.partner_key limit 1),
    (select m.rk from rp m where m.reg_id = x.id and m.pkey = x.partner_key limit 1)
  from base x
  order by x.created_at;
$$;
revoke all on function public.my_regs() from public;
grant execute on function public.my_regs() to authenticated;

-- scorekeepers: add who is paying for both
drop function if exists public.admin_regs(text);
create function public.admin_regs(p_event text)
returns table (id uuid, division text, status text, paid boolean, team_name text, slot text, note text, created_at timestamptz,
               p1_name text, p1_email text, p1_phone text, p1_dupr text, p1_rating numeric,
               p2_name text, p2_email text, p2_phone text, p2_dupr text, p2_rating numeric, partner_email text, partner_name text,
               p1_singles numeric, p2_singles numeric,
               p1_nr_d boolean, p1_self_d numeric, p1_nr_s boolean, p1_self_s numeric,
               p2_nr_d boolean, p2_self_d numeric, p2_nr_s boolean, p2_self_s numeric,
               pay_sent_at timestamptz, p1_waiver timestamptz, p2_waiver timestamptz, pays_both_name text,
               p1_n int, p2_n int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_editor() then raise exception 'not allowed'; end if;
  return query
  with rp as (select * from public.reg_people())
  select r.id, r.division, r.status, r.paid, r.team_name, r.slot, r.note, r.created_at,
    a.name, a.email, a.phone, a.dupr_id, a.dupr_rating, b.name, b.email, b.phone, b.dupr_id, b.dupr_rating, r.partner_email, r.partner_name,
    a.dupr_singles, b.dupr_singles,
    a.nr_d, a.self_d, a.nr_s, a.self_s, b.nr_d, b.self_d, b.nr_s, b.self_s,
    r.pay_sent_at, a.waiver_at, b.waiver_at, (select c.name from players c where c.id = r.pays_both),
    (select m.n from rp m where m.reg_id = r.id and m.pkey = r.p1::text limit 1),
    (select m.n from rp m where m.reg_id = r.id and m.pkey = r.p2::text limit 1)
  from registrations r join players a on a.id = r.p1 left join players b on b.id = r.p2
  where r.event_id = p_event order by r.division, r.created_at;
end $$;
revoke all on function public.admin_regs(text) from public;
grant execute on function public.admin_regs(text) to authenticated;
