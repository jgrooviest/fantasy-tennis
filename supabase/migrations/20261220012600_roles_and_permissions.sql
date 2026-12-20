-- Phase 1, part 2: sign-in hookup, commissioner vs member roles, and row level
-- security (RLS) on every table.
--
-- How the rules read, in plain words:
--   * Everything requires sign-in. Signed-out visitors can read nothing.
--   * You see a league's data only if you belong to that league.
--   * Commissioners manage their league: seasons, members, tournament types,
--     tournaments, and fixing anyone's picks.
--   * Members manage only their own picks, and only before the deadline.
--   * Other members' picks stay hidden until the tournament starts.
--   * People join a season only while it is in setup.
--   * Shared tennis data is readable by everyone signed in and editable by
--     commissioners.
--
-- The project has automatic API access for new tables turned off, so each
-- table's access is granted explicitly at the end of this file.

-- ---------------------------------------------------------------------------
-- Helper functions
-- ---------------------------------------------------------------------------
-- These live in a "private" schema that the website's API cannot call
-- directly. They run with elevated rights (security definer) so the policies
-- below can look up membership without tripping over their own rules.

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated, service_role;

create function private.is_league_member(p_league_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.league_members m
    where m.league_id = p_league_id and m.user_id = (select auth.uid())
  );
$$;

create function private.is_league_commissioner(p_league_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.league_members m
    where m.league_id = p_league_id
      and m.user_id = (select auth.uid())
      and m.role = 'commissioner'
  );
$$;

create function private.is_commissioner_anywhere()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.league_members m
    where m.user_id = (select auth.uid()) and m.role = 'commissioner'
  );
$$;

create function private.shares_league_with(p_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.league_members mine
    join public.league_members theirs on theirs.league_id = mine.league_id
    where mine.user_id = (select auth.uid()) and theirs.user_id = p_user_id
  );
$$;

create function private.season_league_id(p_season_id uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select s.league_id from public.seasons s where s.id = p_season_id;
$$;

create function private.tournament_league_id(p_tournament_id uuid)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select s.league_id
  from public.tournaments t
  join public.seasons s on s.id = t.season_id
  where t.id = p_tournament_id;
$$;

-- True when the signed-in person is playing in the tournament's season and
-- the pick deadline has not passed.
create function private.can_edit_own_picks(p_tournament_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.tournaments t
    join public.season_participants p on p.season_id = t.season_id
    where t.id = p_tournament_id
      and p.user_id = (select auth.uid())
      and now() < t.picks_due_at
  );
$$;

-- True when the signed-in person may see everyone's picks for a tournament:
-- commissioners always, participants once the tournament has started.
create function private.can_view_all_picks(p_tournament_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.tournaments t
    join public.seasons s on s.id = t.season_id
    where t.id = p_tournament_id
      and (
        exists (
          select 1 from public.league_members m
          where m.league_id = s.league_id
            and m.user_id = (select auth.uid())
            and m.role = 'commissioner'
        )
        or (
          now() >= t.starts_at
          and exists (
            select 1 from public.season_participants p
            where p.season_id = t.season_id and p.user_id = (select auth.uid())
          )
        )
      )
  );
$$;

revoke all on all functions in schema private from public, anon;
grant execute on all functions in schema private to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Automatic actions (triggers)
-- ---------------------------------------------------------------------------

-- Create a profile whenever someone signs up. The display name comes from the
-- sign-up form, or the part of the email before the @.
create function private.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles (id, display_name)
  values (
    new.id,
    left(coalesce(
      nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''),
      split_part(new.email, '@', 1),
      'Player'
    ), 60)
  );
  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function private.handle_new_user();

-- Whoever creates a league becomes its first commissioner, and the league
-- starts with the two usual tournament types.
create function private.handle_new_league()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.league_members (league_id, user_id, role)
  values (new.id, new.created_by, 'commissioner');

  insert into public.tournament_types (league_id, name)
  values (new.id, 'Major'), (new.id, 'Masters 1000');

  return new;
end;
$$;

create trigger on_league_created
  after insert on public.leagues
  for each row execute function private.handle_new_league();

-- A league can never be left without a commissioner.
create function private.keep_one_commissioner()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- Deleting the whole league removes its members too; that is fine.
  if not exists (select 1 from public.leagues l where l.id = old.league_id) then
    return coalesce(new, old);
  end if;

  if old.role = 'commissioner'
     and (tg_op = 'DELETE' or new.role <> 'commissioner')
     and not exists (
       select 1 from public.league_members m
       where m.league_id = old.league_id
         and m.role = 'commissioner'
         and m.user_id <> old.user_id
     )
  then
    raise exception 'A league needs at least one commissioner.';
  end if;

  return coalesce(new, old);
end;
$$;

create trigger keep_one_commissioner
  before update or delete on public.league_members
  for each row execute function private.keep_one_commissioner();

-- People join a season only while it is in setup, and only if they belong to
-- the league.
create function private.check_season_join()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_league_id uuid;
  v_status public.season_status;
begin
  select s.league_id, s.status into v_league_id, v_status
  from public.seasons s where s.id = new.season_id;

  if v_status <> 'setup' then
    raise exception 'This season has already started, so nobody new can join it.';
  end if;

  if not exists (
    select 1 from public.league_members m
    where m.league_id = v_league_id and m.user_id = new.user_id
  ) then
    raise exception 'Only league members can join a season.';
  end if;

  return new;
end;
$$;

create trigger check_season_join
  before insert or update on public.season_participants
  for each row execute function private.check_season_join();

-- A tournament's type must belong to the same league as its season.
create function private.check_tournament_type()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.tournament_types tt
    join public.seasons s on s.league_id = tt.league_id
    where tt.id = new.tournament_type_id and s.id = new.season_id
  ) then
    raise exception 'That tournament type belongs to a different league.';
  end if;
  return new;
end;
$$;

create trigger check_tournament_type
  before insert or update on public.tournaments
  for each row execute function private.check_tournament_type();

-- Picks: the player must be on the right tour, the person must be playing in
-- the season, and we record who saved the pick and when.
create function private.prepare_pick()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1 from public.players p
    where p.id = new.player_id and p.tour = new.tour
  ) then
    raise exception 'That player is not on the % tour.', new.tour;
  end if;

  if not exists (
    select 1
    from public.tournaments t
    join public.season_participants sp on sp.season_id = t.season_id
    where t.id = new.tournament_id and sp.user_id = new.user_id
  ) then
    raise exception 'Picks can only be made for people playing in this season.';
  end if;

  new.entered_by := (select auth.uid());
  new.updated_at := now();
  return new;
end;
$$;

create trigger prepare_pick
  before insert or update on public.picks
  for each row execute function private.prepare_pick();

-- ---------------------------------------------------------------------------
-- Joining a season with an invite code
-- ---------------------------------------------------------------------------
-- The website calls this when someone enters an invite code. It adds them to
-- the league (as a member) and to the season, only while the season is in
-- setup. Returns the season's id.

create function public.join_season(p_invite_code text)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user_id uuid := (select auth.uid());
  v_season public.seasons%rowtype;
begin
  if v_user_id is null then
    raise exception 'Please sign in first.';
  end if;

  select * into v_season
  from public.seasons s
  where s.invite_code = lower(trim(p_invite_code));

  if not found then
    raise exception 'That invite code does not match any season.';
  end if;

  if v_season.status <> 'setup' then
    raise exception 'This season has already started, so nobody new can join it.';
  end if;

  insert into public.league_members (league_id, user_id, role)
  values (v_season.league_id, v_user_id, 'member')
  on conflict (league_id, user_id) do nothing;

  insert into public.season_participants (season_id, user_id)
  values (v_season.id, v_user_id)
  on conflict (season_id, user_id) do nothing;

  return v_season.id;
end;
$$;

revoke all on function public.join_season(text) from public, anon;
grant execute on function public.join_season(text) to authenticated;

-- ---------------------------------------------------------------------------
-- Row level security policies
-- ---------------------------------------------------------------------------

alter table public.profiles enable row level security;
alter table public.leagues enable row level security;
alter table public.league_members enable row level security;
alter table public.seasons enable row level security;
alter table public.season_participants enable row level security;
alter table public.tournament_types enable row level security;
alter table public.players enable row level security;
alter table public.tennis_events enable row level security;
alter table public.event_rankings enable row level security;
alter table public.event_results enable row level security;
alter table public.tournaments enable row level security;
alter table public.picks enable row level security;

-- profiles ------------------------------------------------------------------
create policy "See yourself and people in your leagues"
  on public.profiles for select to authenticated
  using (id = (select auth.uid()) or private.shares_league_with(id));

create policy "Edit your own profile"
  on public.profiles for update to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- leagues -------------------------------------------------------------------
create policy "Members see their leagues"
  on public.leagues for select to authenticated
  using (created_by = (select auth.uid()) or private.is_league_member(id));

create policy "Anyone signed in can start a league"
  on public.leagues for insert to authenticated
  with check (created_by = (select auth.uid()));

create policy "Commissioners edit their league"
  on public.leagues for update to authenticated
  using (private.is_league_commissioner(id))
  with check (private.is_league_commissioner(id));

create policy "Commissioners delete their league"
  on public.leagues for delete to authenticated
  using (private.is_league_commissioner(id));

-- league_members ------------------------------------------------------------
create policy "Members see who is in their league"
  on public.league_members for select to authenticated
  using (private.is_league_member(league_id));

create policy "Commissioners add members"
  on public.league_members for insert to authenticated
  with check (private.is_league_commissioner(league_id));

create policy "Commissioners change roles"
  on public.league_members for update to authenticated
  using (private.is_league_commissioner(league_id))
  with check (private.is_league_commissioner(league_id));

create policy "Commissioners remove members"
  on public.league_members for delete to authenticated
  using (private.is_league_commissioner(league_id));

-- seasons -------------------------------------------------------------------
create policy "Members see their league's seasons"
  on public.seasons for select to authenticated
  using (private.is_league_member(league_id));

create policy "Commissioners create seasons"
  on public.seasons for insert to authenticated
  with check (private.is_league_commissioner(league_id));

create policy "Commissioners edit seasons"
  on public.seasons for update to authenticated
  using (private.is_league_commissioner(league_id))
  with check (private.is_league_commissioner(league_id));

create policy "Commissioners delete seasons"
  on public.seasons for delete to authenticated
  using (private.is_league_commissioner(league_id));

-- season_participants -------------------------------------------------------
create policy "Members see who is playing"
  on public.season_participants for select to authenticated
  using (private.is_league_member(private.season_league_id(season_id)));

create policy "Commissioners add players to a season"
  on public.season_participants for insert to authenticated
  with check (private.is_league_commissioner(private.season_league_id(season_id)));

create policy "Commissioners remove players from a season"
  on public.season_participants for delete to authenticated
  using (private.is_league_commissioner(private.season_league_id(season_id)));

-- tournament_types ----------------------------------------------------------
create policy "Members see tournament types"
  on public.tournament_types for select to authenticated
  using (private.is_league_member(league_id));

create policy "Commissioners add tournament types"
  on public.tournament_types for insert to authenticated
  with check (private.is_league_commissioner(league_id));

create policy "Commissioners edit tournament types"
  on public.tournament_types for update to authenticated
  using (private.is_league_commissioner(league_id))
  with check (private.is_league_commissioner(league_id));

create policy "Commissioners delete tournament types"
  on public.tournament_types for delete to authenticated
  using (private.is_league_commissioner(league_id));

-- tournaments ---------------------------------------------------------------
create policy "Members see their season's tournaments"
  on public.tournaments for select to authenticated
  using (private.is_league_member(private.season_league_id(season_id)));

create policy "Commissioners add tournaments"
  on public.tournaments for insert to authenticated
  with check (private.is_league_commissioner(private.season_league_id(season_id)));

create policy "Commissioners edit tournaments"
  on public.tournaments for update to authenticated
  using (private.is_league_commissioner(private.season_league_id(season_id)))
  with check (private.is_league_commissioner(private.season_league_id(season_id)));

create policy "Commissioners delete tournaments"
  on public.tournaments for delete to authenticated
  using (private.is_league_commissioner(private.season_league_id(season_id)));

-- picks ---------------------------------------------------------------------
create policy "See your own picks, and others' once the tournament starts"
  on public.picks for select to authenticated
  using (user_id = (select auth.uid()) or private.can_view_all_picks(tournament_id));

create policy "Make your own picks before the deadline, or any as commissioner"
  on public.picks for insert to authenticated
  with check (
    (user_id = (select auth.uid()) and private.can_edit_own_picks(tournament_id))
    or private.is_league_commissioner(private.tournament_league_id(tournament_id))
  );

create policy "Change your own picks before the deadline, or any as commissioner"
  on public.picks for update to authenticated
  using (
    (user_id = (select auth.uid()) and private.can_edit_own_picks(tournament_id))
    or private.is_league_commissioner(private.tournament_league_id(tournament_id))
  )
  with check (
    (user_id = (select auth.uid()) and private.can_edit_own_picks(tournament_id))
    or private.is_league_commissioner(private.tournament_league_id(tournament_id))
  );

create policy "Remove your own picks before the deadline, or any as commissioner"
  on public.picks for delete to authenticated
  using (
    (user_id = (select auth.uid()) and private.can_edit_own_picks(tournament_id))
    or private.is_league_commissioner(private.tournament_league_id(tournament_id))
  );

-- shared tennis data --------------------------------------------------------
create policy "Everyone signed in sees players"
  on public.players for select to authenticated using (true);
create policy "Commissioners add players"
  on public.players for insert to authenticated
  with check (private.is_commissioner_anywhere());
create policy "Commissioners edit players"
  on public.players for update to authenticated
  using (private.is_commissioner_anywhere())
  with check (private.is_commissioner_anywhere());
create policy "Commissioners delete players"
  on public.players for delete to authenticated
  using (private.is_commissioner_anywhere());

create policy "Everyone signed in sees events"
  on public.tennis_events for select to authenticated using (true);
create policy "Commissioners add events"
  on public.tennis_events for insert to authenticated
  with check (private.is_commissioner_anywhere());
create policy "Commissioners edit events"
  on public.tennis_events for update to authenticated
  using (private.is_commissioner_anywhere())
  with check (private.is_commissioner_anywhere());
create policy "Commissioners delete events"
  on public.tennis_events for delete to authenticated
  using (private.is_commissioner_anywhere());

create policy "Everyone signed in sees rankings"
  on public.event_rankings for select to authenticated using (true);
create policy "Commissioners add rankings"
  on public.event_rankings for insert to authenticated
  with check (private.is_commissioner_anywhere());
create policy "Commissioners edit rankings"
  on public.event_rankings for update to authenticated
  using (private.is_commissioner_anywhere())
  with check (private.is_commissioner_anywhere());
create policy "Commissioners delete rankings"
  on public.event_rankings for delete to authenticated
  using (private.is_commissioner_anywhere());

create policy "Everyone signed in sees results"
  on public.event_results for select to authenticated using (true);
create policy "Commissioners add results"
  on public.event_results for insert to authenticated
  with check (private.is_commissioner_anywhere());
create policy "Commissioners edit results"
  on public.event_results for update to authenticated
  using (private.is_commissioner_anywhere())
  with check (private.is_commissioner_anywhere());
create policy "Commissioners delete results"
  on public.event_results for delete to authenticated
  using (private.is_commissioner_anywhere());

-- ---------------------------------------------------------------------------
-- API access (granted table by table)
-- ---------------------------------------------------------------------------
-- Signed-out visitors ("anon") get nothing. Signed-in people ("authenticated")
-- get only the columns they are meant to write; RLS above decides which rows.
-- The server-only "service_role" gets full access for future admin jobs such
-- as the rankings sync. It is never used in the browser.

grant select, update (display_name) on public.profiles to authenticated;

grant select, insert (name), update (name), delete on public.leagues to authenticated;

grant select, insert (league_id, user_id, role), update (role), delete
  on public.league_members to authenticated;

grant select, insert (league_id, name, status), update (name, status), delete
  on public.seasons to authenticated;

grant select, insert (season_id, user_id), delete
  on public.season_participants to authenticated;

grant select, insert (league_id, name), update (name), delete
  on public.tournament_types to authenticated;

grant select,
  insert (season_id, event_id, tournament_type_id, name, sequence, picks_due_at, starts_at),
  update (event_id, tournament_type_id, name, sequence, picks_due_at, starts_at),
  delete
  on public.tournaments to authenticated;

grant select, insert (tournament_id, user_id, tour, bracket, player_id), update (player_id), delete
  on public.picks to authenticated;

grant select, insert (tour, full_name, country_code, external_id),
  update (tour, full_name, country_code, external_id), delete
  on public.players to authenticated;

grant select, insert (name, starts_on, ends_on), update (name, starts_on, ends_on), delete
  on public.tennis_events to authenticated;

grant select, insert (event_id, player_id, rank), update (rank), delete
  on public.event_rankings to authenticated;

grant select, insert (event_id, player_id, result), update (result), delete
  on public.event_results to authenticated;

grant all on
  public.profiles, public.leagues, public.league_members, public.seasons,
  public.season_participants, public.tournament_types, public.tournaments,
  public.picks, public.players, public.tennis_events, public.event_rankings,
  public.event_results
  to service_role;
