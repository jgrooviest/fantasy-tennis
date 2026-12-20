import Link from "next/link";
import { Suspense } from "react";
import { createClient } from "@/lib/supabase/server";
import { signOut } from "./login/actions";

export default function Home() {
  return (
    <main className="flex flex-1 flex-col items-center justify-center gap-4 bg-zinc-50 px-6 text-center dark:bg-black">
      <h1 className="text-4xl font-semibold tracking-tight text-zinc-900 dark:text-zinc-50">
        Fantasy Tennis 2027
      </h1>
      <p className="max-w-md text-lg text-zinc-600 dark:text-zinc-400">
        The league site is under construction. Picks, standings and results
        will live here.
      </p>
      <Suspense fallback={<p className="text-sm text-zinc-500">Checking sign-in…</p>}>
        <SignInStatus />
      </Suspense>
    </main>
  );
}

async function SignInStatus() {
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user) {
    return (
      <Link
        href="/login"
        className="rounded-md bg-zinc-900 px-4 py-2 font-medium text-white hover:bg-zinc-700 dark:bg-zinc-50 dark:text-zinc-900"
      >
        Sign in
      </Link>
    );
  }

  const { data: profile } = await supabase
    .from("profiles")
    .select("display_name")
    .eq("id", user.id)
    .maybeSingle();

  return (
    <div className="flex flex-col items-center gap-3">
      <p className="text-zinc-800 dark:text-zinc-200">
        Signed in as <strong>{profile?.display_name ?? user.email}</strong>
      </p>
      <form action={signOut}>
        <button className="text-sm text-zinc-600 underline dark:text-zinc-400">Sign out</button>
      </form>
    </div>
  );
}
