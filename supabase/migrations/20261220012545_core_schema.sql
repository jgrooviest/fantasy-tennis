-- Phase 1, part 1: the core tables.
--
-- Two groups of data live here:
--   * League data (leagues, seasons, members, tournaments, picks). Every row
--     traces back to one league, so a second league is just more rows.
--   * Tennis data (players, real-world events, ranking snapshots, results).
--     It is shared by every league and kept apart from picks.
--
-- Scoring, point values and bonuses are deliberately left out of this phase.
-- Permissions (row level security) are added in the next migration.

-- ---------------------------------------------------------------------------
-- Fixed lists of allowed values
-- ---------------------------------------------------------------------------

create type public.league_role as enum ('commissioner', 'member');

-- setup: the commissioner is building the season and people can join.
-- active: the season has started; nobody new can join.
-- completed: the season is over and kept for history.
create type public.season_status as enum ('setup', 'active', 'completed');

create type public.tour as enum ('ATP', 'WTA');

create type public.ranking_bracket as enum ('1-5', '6-10', '11-20', '21-200');

create type public.tournament_result as enum (
  'winner', 'finalist', 'semifinal', 'quarterfinal', 'earlier_round'
);

-- ---------------------------------------------------------------------------
-- People
-- ---------------------------------------------------------------------------

-- One row per signed-up person, created automatically at sign-up.
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  display_name text not null check (char_length(display_name) between 1 and 60),
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Leagues, seasons and membership
-- ---------------------------------------------------------------------------

create table public.leagues (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  created_by uuid not null default auth.uid() references public.profiles (id),
  created_at timestamptz not null default now()
);

-- Who belongs to a league, and whether they are a commissioner or a member.
create table public.league_members (
  league_id uuid not null references public.leagues (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role public.league_role not null default 'member',
  joined_at timestamptz not null default now(),
  primary key (league_id, user_id)
);

create index league_members_user_id_idx on public.league_members (user_id);

create table public.seasons (
  id uuid primary key default gen_random_uuid(),
  league_id uuid not null references public.leagues (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  status public.season_status not null default 'setup',
  -- Shared with players so they can join while the season is in setup.
  invite_code text not null unique default substr(md5(gen_random_uuid()::text), 1, 10),
  created_at timestamptz not null default now(),
  unique (league_id, name)
);

-- Who is playing in a given season. People join only while the season is in
-- setup (enforced in the next migration).
create table public.season_participants (
  season_id uuid not null references public.seasons (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  joined_at timestamptz not null default now(),
  primary key (season_id, user_id)
);

create index season_participants_user_id_idx on public.season_participants (user_id);

-- ---------------------------------------------------------------------------
-- Tournament setup (per league)
-- ---------------------------------------------------------------------------

-- Kinds of tournament a league uses, such as "Major" or "Masters 1000".
-- Point values per type come in the scoring phase.
create table public.tournament_types (
  id uuid primary key default gen_random_uuid(),
  league_id uuid not null references public.leagues (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  created_at timestamptz not null default now(),
  unique (league_id, name)
);

-- ---------------------------------------------------------------------------
-- Tennis data (shared by every league)
-- ---------------------------------------------------------------------------

create table public.players (
  id uuid primary key default gen_random_uuid(),
  tour public.tour not null,
  full_name text not null check (char_length(full_name) between 1 and 100),
  country_code text check (country_code ~ '^[A-Z]{3}$'),
  -- ID from an outside tennis data source, for the later automatic sync.
  external_id text,
  created_at timestamptz not null default now(),
  unique (tour, external_id)
);

-- A real-world tournament, such as the 2027 Australian Open.
create table public.tennis_events (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 100),
  starts_on date not null,
  ends_on date,
  created_at timestamptz not null default now(),
  check (ends_on is null or ends_on >= starts_on)
);

-- The ranking snapshot used for an event (rankings are static for now).
create table public.event_rankings (
  event_id uuid not null references public.tennis_events (id) on delete cascade,
  player_id uuid not null references public.players (id) on delete cascade,
  rank integer not null check (rank > 0),
  primary key (event_id, player_id)
);

-- How far each player got in an event.
create table public.event_results (
  event_id uuid not null references public.tennis_events (id) on delete cascade,
  player_id uuid not null references public.players (id) on delete cascade,
  result public.tournament_result not null,
  primary key (event_id, player_id)
);

-- ---------------------------------------------------------------------------
-- A season's tournaments and picks
-- ---------------------------------------------------------------------------

-- The tournaments a commissioner puts in a season: as many as they like, each
-- with its own name and type.
create table public.tournaments (
  id uuid primary key default gen_random_uuid(),
  season_id uuid not null references public.seasons (id) on delete cascade,
  -- The real-world event this tournament follows; can be linked later.
  event_id uuid references public.tennis_events (id) on delete restrict,
  tournament_type_id uuid not null references public.tournament_types (id) on delete restrict,
  name text not null check (char_length(name) between 1 and 100),
  -- Order within the season (1, 2, 3, ...).
  sequence integer not null check (sequence > 0),
  picks_due_at timestamptz not null,
  -- When play begins; picks become visible to other members from here.
  starts_at timestamptz not null,
  created_at timestamptz not null default now(),
  check (picks_due_at <= starts_at),
  unique (season_id, sequence)
);

create index tournaments_event_id_idx on public.tournaments (event_id);
create index tournaments_type_id_idx on public.tournaments (tournament_type_id);

-- One row per pick: a member picks one player per tour per ranking bracket.
create table public.picks (
  id uuid primary key default gen_random_uuid(),
  tournament_id uuid not null references public.tournaments (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  tour public.tour not null,
  bracket public.ranking_bracket not null,
  player_id uuid not null references public.players (id) on delete restrict,
  -- Who last saved the pick (the member, or a commissioner on their behalf).
  entered_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tournament_id, user_id, tour, bracket),
  unique (tournament_id, user_id, player_id)
);

create index picks_user_id_idx on public.picks (user_id);
create index picks_player_id_idx on public.picks (player_id);
create index picks_entered_by_idx on public.picks (entered_by);
