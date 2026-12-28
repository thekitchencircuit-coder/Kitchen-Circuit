-- Matches TKC has sent to DUPR (server-only; read/written by the dupr Edge Function).
create table if not exists dupr_matches (
  identifier text primary key,
  match_code text,
  club_id bigint,
  event text not null,
  bracket text,
  match_date date not null,
  format text not null,
  team_a jsonb not null,
  team_b jsonb not null,
  status text not null default 'uploaded',
  last_error text,
  created_by text,
  env text not null default 'uat',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table dupr_matches enable row level security;
grant select, insert, update on table dupr_matches to service_role;

-- Dec 28: DUPR+ (premium) events and event link on uploaded matches
alter table events add column if not exists dupr_plus boolean not null default false;
alter table dupr_matches add column if not exists event_id text;
