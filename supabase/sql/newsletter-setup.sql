-- Kitchen Circuit: newsletter sign-ups from the website.
-- Run once in Supabase > SQL Editor. Safe to run again: it never deletes subscribers.
--
-- See who is on the list:   select email, joined_at from public.newsletter where left_at is null order by joined_at desc;
-- List for sending (each email MUST include that person's own unsubscribe link):
--   select email, 'https://thekitchencircuit.ca/unsubscribe?t=' || token as unsubscribe from public.newsletter where left_at is null;

create table if not exists public.newsletter (
  email      text primary key,
  token      uuid not null unique default gen_random_uuid(),
  joined_at  timestamptz not null default now(),
  left_at    timestamptz,
  consent    text not null
);
alter table public.newsletter enable row level security;   -- no policies: the website can never read the list
revoke all on public.newsletter from anon, authenticated;

-- sign up. Gives the same answer whether or not the address was already on the list.
create or replace function public.newsletter_join(p_email text) returns text
language plpgsql security definer set search_path = public as $$
declare e text := lower(trim(coalesce(p_email, '')));
begin
  if length(e) > 254 or e !~ '^[^\s@<>"'',;]+@[^\s@<>"'',;]+\.[^\s@<>"'',;]+$' then return 'invalid'; end if;
  if (select count(*) from newsletter where joined_at > now() - interval '1 hour') >= 200 then return 'busy'; end if;
  insert into newsletter (email, consent)
  values (e, 'Website form: agreed to emails from The Kitchen Circuit about tournaments, registration and results; can unsubscribe any time')
  on conflict (email) do update set joined_at = now(), left_at = null, consent = excluded.consent
    where newsletter.left_at is not null;
  return 'ok';
end $$;

-- unsubscribe with the private code from that person's own link
create or replace function public.newsletter_leave(p_token uuid) returns text
language plpgsql security definer set search_path = public as $$
begin
  update newsletter set left_at = coalesce(left_at, now()) where token = p_token;
  return case when found then 'ok' else 'unknown' end;
end $$;

revoke all on function public.newsletter_join(text), public.newsletter_leave(uuid) from public;
grant execute on function public.newsletter_join(text), public.newsletter_leave(uuid) to anon, authenticated;
