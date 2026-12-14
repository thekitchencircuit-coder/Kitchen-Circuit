-- Kitchen Circuit: let referees and court runners enter scores on event-day boards (?e=jan16, ?e=jan17, ...).
-- Paste into Supabase > SQL Editor and Run. Adds two rules; nothing existing is changed.
drop policy if exists "refs event insert" on public.docs;
create policy "refs event insert" on public.docs for insert to authenticated
  with check (public.is_ref() and path ~ '^(t/)?e/[a-z0-9-]{1,6}/(ref|scores)/');
drop policy if exists "refs event update" on public.docs;
create policy "refs event update" on public.docs for update to authenticated
  using (public.is_ref() and path ~ '^(t/)?e/[a-z0-9-]{1,6}/(ref|scores)/')
  with check (public.is_ref() and path ~ '^(t/)?e/[a-z0-9-]{1,6}/(ref|scores)/');
select 'Event boards are ready for referees' as done;
