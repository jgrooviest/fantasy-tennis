# Database (Supabase)

## What a migration is

A migration is a small SQL file that makes one change to the database, such
as adding tables or permission rules. The files in `migrations/` run in order,
oldest first, so any database (yours, Dylan's, staging, production) can be
built to exactly the same shape from scratch. To change the database later, we
add a new migration instead of editing an old one.

## What is here

- `migrations/20261220012545_core_schema.sql`: the tables (leagues, seasons,
  members, tournament types, tournaments, players, real-world events, ranking
  snapshots, results, picks).
- `migrations/20261220012600_roles_and_permissions.sql`: sign-up profiles,
  commissioner vs member roles, row level security on every table, the
  invite-code join, and explicit API grants per table.
- `tests/rls.test.mjs`: checks the permission rules in a throwaway in-memory
  database. Run it with `npm run test:db` (no Docker needed).

## Applying migrations to the Supabase project

```powershell
npx supabase login
npx supabase link --project-ref YOUR-PROJECT-ID
npx supabase db push
```

`login` opens a browser to sign in. `link` asks for the database password you
chose when creating the project. `db push` runs any migrations the project has
not run yet.

## Secrets

Only the project URL and the anon (publishable) key go in the app, through
`.env.local` and Vercel's environment variables. Never commit keys, and never
put the service role (secret) key in the app.
