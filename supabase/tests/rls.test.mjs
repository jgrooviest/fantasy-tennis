// Checks the database migrations and their permission rules without needing
// Docker or a real Supabase project. It runs every migration in an in-memory
// Postgres (PGlite) with a small stand-in for Supabase's "auth" schema, then
// acts as different people to confirm who can see and change what.
//
// Run with: npm run test:db

import { PGlite } from "@electric-sql/pglite";
import { readdirSync, readFileSync } from "node:fs";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";

const here = dirname(fileURLToPath(import.meta.url));
const migrationsDir = join(here, "..", "migrations");

const db = new PGlite();

// Stand-in for what Supabase provides out of the box.
await db.exec(`
  create role anon nologin;
  create role authenticated nologin;
  create role service_role nologin bypassrls;
  grant usage on schema public to anon, authenticated, service_role;

  create schema auth;
  create table auth.users (
    id uuid primary key,
    email text,
    raw_user_meta_data jsonb default '{}'::jsonb
  );
  create function auth.uid() returns uuid language sql stable as $$
    select nullif(current_setting('test.uid', true), '')::uuid
  $$;
  grant usage on schema auth to anon, authenticated, service_role;
  grant execute on function auth.uid() to anon, authenticated, service_role;
`);

for (const file of readdirSync(migrationsDir).filter((f) => f.endsWith(".sql")).sort()) {
  await db.exec(readFileSync(join(migrationsDir, file), "utf8"));
}

const ids = {
  jadon: "00000000-0000-0000-0000-00000000000a",
  dylan: "00000000-0000-0000-0000-00000000000b",
  casey: "00000000-0000-0000-0000-00000000000c",
  late: "00000000-0000-0000-0000-00000000000d",
};

await db.exec(`
  insert into auth.users (id, email, raw_user_meta_data) values
    ('${ids.jadon}', 'jadon@example.com', '{"display_name":"Jadon"}'),
    ('${ids.dylan}', 'dylan@example.com', '{}'),
    ('${ids.casey}', 'casey@example.com', '{}'),
    ('${ids.late}',  'late@example.com',  '{}');
`);

// Run SQL as a signed-in person (or as a signed-out visitor when who is null).
async function as(who, sql, params = []) {
  await db.exec("reset role");
  await db.exec(`select set_config('test.uid', '${who ? ids[who] : ""}', false)`);
  await db.exec(`set role ${who ? "authenticated" : "anon"}`);
  try {
    return (await db.query(sql, params)).rows;
  } finally {
    await db.exec("reset role");
  }
}

async function fails(who, sql, pattern) {
  await assert.rejects(() => as(who, sql), pattern);
}

let passed = 0;
async function check(name, fn) {
  await fn();
  passed += 1;
  console.log(`  ok  ${name}`);
}

console.log("Database permission checks");

await check("sign-up creates a profile with a display name", async () => {
  const rows = await db.query("select id, display_name from public.profiles order by display_name");
  assert.equal(rows.rows.length, 4);
  assert.ok(rows.rows.some((r) => r.display_name === "Jadon"));
  assert.ok(rows.rows.some((r) => r.display_name === "dylan"));
});

let leagueId;
await check("creating a league makes you its commissioner and adds default types", async () => {
  [{ id: leagueId }] = await as("jadon", "insert into public.leagues (name) values ('Grand Slam Club') returning id");
  const members = await as("jadon", "select user_id, role from public.league_members");
  assert.deepEqual(members, [{ user_id: ids.jadon, role: "commissioner" }]);
  const types = await as("jadon", "select name from public.tournament_types order by name");
  assert.deepEqual(types.map((t) => t.name), ["Major", "Masters 1000"]);
});

await check("signed-out visitors can read nothing", async () => {
  await fails(null, "select * from public.leagues", /permission denied/);
  await fails(null, "select * from public.players", /permission denied/);
});

await check("non-members cannot see the league", async () => {
  assert.equal((await as("casey", "select * from public.leagues")).length, 0);
});

let seasonId, inviteCode;
await check("commissioner creates a season; members cannot", async () => {
  [{ id: seasonId, invite_code: inviteCode }] = await as(
    "jadon",
    `insert into public.seasons (league_id, name) values ('${leagueId}', '2027') returning id, invite_code`,
  );
  await as("jadon", `insert into public.season_participants (season_id, user_id) values ('${seasonId}', '${ids.jadon}')`);
  await fails("casey", `insert into public.seasons (league_id, name) values ('${leagueId}', '2028')`, /row-level security/);
});

await check("people join with the invite code while the season is in setup", async () => {
  await as("dylan", `select public.join_season('${inviteCode}')`);
  await as("casey", `select public.join_season('${inviteCode.toUpperCase()}')`);
  const players = await as("dylan", "select user_id from public.season_participants order by user_id");
  assert.equal(players.length, 3);
  const role = await as("dylan", `select role from public.league_members where user_id = '${ids.dylan}'`);
  assert.deepEqual(role, [{ role: "member" }]);
});

await check("members can see each other's profiles, outsiders cannot", async () => {
  assert.equal((await as("dylan", "select * from public.profiles")).length, 3);
  assert.equal((await as("late", "select * from public.profiles")).length, 1);
});

await check("members cannot promote themselves to commissioner", async () => {
  const updated = await as("dylan", `update public.league_members set role = 'commissioner' where user_id = '${ids.dylan}' returning *`);
  assert.equal(updated.length, 0);
});

await check("the last commissioner cannot be removed or demoted", async () => {
  await fails("jadon", `update public.league_members set role = 'member' where user_id = '${ids.jadon}'`, /at least one commissioner/);
});

// Tennis data and a tournament.
let atpTop, atpOther, wtaTop, tournamentId;
await check("commissioners add shared tennis data; members cannot", async () => {
  [{ id: atpTop }] = await as("jadon", "insert into public.players (tour, full_name) values ('ATP', 'Player A') returning id");
  [{ id: atpOther }] = await as("jadon", "insert into public.players (tour, full_name) values ('ATP', 'Player B') returning id");
  [{ id: wtaTop }] = await as("jadon", "insert into public.players (tour, full_name) values ('WTA', 'Player C') returning id");
  await fails("dylan", "insert into public.players (tour, full_name) values ('ATP', 'Sneaky')", /row-level security/);
  assert.equal((await as("casey", "select * from public.players")).length, 3);
});

await check("commissioner sets up a tournament with its own name and type", async () => {
  const [{ id: majorId }] = await as("jadon", "select id from public.tournament_types where name = 'Major'");
  [{ id: tournamentId }] = await as(
    "jadon",
    `insert into public.tournaments (season_id, tournament_type_id, name, sequence, picks_due_at, starts_at)
     values ('${seasonId}', '${majorId}', 'Australian Open', 1, now() + interval '1 day', now() + interval '2 days')
     returning id`,
  );
  await fails(
    "dylan",
    `insert into public.tournaments (season_id, tournament_type_id, name, sequence, picks_due_at, starts_at)
     values ('${seasonId}', '${majorId}', 'Fake Open', 2, now(), now())`,
    /row-level security/,
  );
});

await check("members make their own picks before the deadline", async () => {
  await as("dylan", `insert into public.picks (tournament_id, user_id, tour, bracket, player_id) values ('${tournamentId}', '${ids.dylan}', 'ATP', '1-5', '${atpTop}')`);
  await as("casey", `insert into public.picks (tournament_id, user_id, tour, bracket, player_id) values ('${tournamentId}', '${ids.casey}', 'ATP', '1-5', '${atpOther}')`);
  const [pick] = await as("dylan", "select entered_by from public.picks");
  assert.equal(pick.entered_by, ids.dylan);
});

await check("members cannot make picks for someone else", async () => {
  await fails("dylan", `insert into public.picks (tournament_id, user_id, tour, bracket, player_id) values ('${tournamentId}', '${ids.casey}', 'WTA', '1-5', '${wtaTop}')`, /row-level security/);
});

await check("a pick must be a player from the matching tour", async () => {
  await fails("dylan", `insert into public.picks (tournament_id, user_id, tour, bracket, player_id) values ('${tournamentId}', '${ids.dylan}', 'WTA', '1-5', '${atpOther}')`, /not on the WTA tour/);
});

await check("other members' picks stay hidden before the tournament starts", async () => {
  const seen = await as("dylan", "select user_id from public.picks");
  assert.deepEqual(seen.map((p) => p.user_id), [ids.dylan]);
  assert.equal((await as("jadon", "select * from public.picks")).length, 2, "commissioner sees all");
});

await check("the commissioner can fix someone's pick", async () => {
  const rows = await as("jadon", `update public.picks set player_id = '${atpTop}' where user_id = '${ids.casey}' returning entered_by`);
  assert.deepEqual(rows, [{ entered_by: ids.jadon }]);
});

await check("after the deadline, members can no longer change picks", async () => {
  await db.query(`update public.tournaments set picks_due_at = now() - interval '2 hours', starts_at = now() - interval '1 hour' where id = $1`, [tournamentId]);
  const changed = await as("dylan", `update public.picks set player_id = '${atpOther}' where user_id = '${ids.dylan}' returning *`);
  assert.equal(changed.length, 0);
  await fails("dylan", `insert into public.picks (tournament_id, user_id, tour, bracket, player_id) values ('${tournamentId}', '${ids.dylan}', 'WTA', '1-5', '${wtaTop}')`, /row-level security/);
});

await check("once the tournament starts, members see everyone's picks", async () => {
  assert.equal((await as("dylan", "select * from public.picks")).length, 2);
});

await check("nobody new can join once the season has started", async () => {
  await as("jadon", `update public.seasons set status = 'active' where id = '${seasonId}'`);
  await fails("late", `select public.join_season('${inviteCode}')`, /already started/);
  await fails("jadon", `insert into public.season_participants (season_id, user_id) values ('${seasonId}', '${ids.late}')`, /already started|Only league members/);
});

await check("deleting a league cleans up everything in it", async () => {
  await as("jadon", `delete from public.leagues where id = '${leagueId}'`);
  const left = await db.query("select count(*)::int as n from public.league_members");
  assert.equal(left.rows[0].n, 0);
});

console.log(`\nAll ${passed} checks passed.`);
