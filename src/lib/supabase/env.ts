// The two public Supabase values. They come from .env.local on your computer
// and from Vercel's environment variables in production. Both are safe to
// expose to the browser: row level security in the database decides what
// each person can see and change.
export function supabaseEnv() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
  if (!url || !anonKey) {
    throw new Error(
      "Missing Supabase settings. Add NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY to .env.local, then restart `npm run dev`.",
    );
  }
  return { url, anonKey };
}
