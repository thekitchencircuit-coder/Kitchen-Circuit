-- DUPR SSO links: one row per player who connected their DUPR account.
-- Tokens are server-only: RLS on with no policies, so only the dupr Edge Function (service role) can read or write.
create table if not exists dupr_links (
  player_id uuid primary key references players(id) on delete cascade,
  dupr_id text not null,
  dupr_user_id bigint,
  access_token text not null,
  refresh_token text not null,
  doubles numeric,
  singles numeric,
  entitlements jsonb,
  entitlements_at timestamptz,
  connected_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table dupr_links enable row level security;
create unique index if not exists dupr_links_dupr_id on dupr_links (dupr_id);
alter table players add column if not exists dupr_connected boolean not null default false;
grant select, insert, update, delete on table dupr_links to service_role;
grant select, insert on table players to service_role;
