import Link from "next/link";
import { Suspense } from "react";
import { redirect } from "next/navigation";
import { getCurrentUser } from "@/lib/supabase/server";
import { sendPasswordReset, signIn, signUp } from "./actions";
import { AuthCard, Notice, inputClass, buttonClass, labelClass } from "./ui";

export default function LoginPage({ searchParams }: PageProps<"/login">) {
  return (
    <Suspense>
      <LoginForm searchParams={searchParams} />
    </Suspense>
  );
}

async function LoginForm({ searchParams }: Pick<PageProps<"/login">, "searchParams">) {
  if (await getCurrentUser()) redirect("/");

  const params = await searchParams;
  const mode = params.mode === "signup" ? "signup" : params.mode === "reset" ? "reset" : "signin";
  const error = typeof params.error === "string" ? params.error : undefined;
  const message = typeof params.message === "string" ? params.message : undefined;

  const titles = { signin: "Sign in", signup: "Create an account", reset: "Reset your password" };

  return (
    <AuthCard title={titles[mode]}>
      <Notice error={error} message={message} />

      {mode === "reset" ? (
        <form action={sendPasswordReset} className="flex flex-col gap-4">
          <label className={labelClass}>
            Email
            <input name="email" type="email" required autoComplete="email" className={inputClass} />
          </label>
          <button className={buttonClass}>Send reset link</button>
        </form>
      ) : (
        <form action={mode === "signup" ? signUp : signIn} className="flex flex-col gap-4">
          {mode === "signup" && (
            <label className={labelClass}>
              Your name (shown in the league)
              <input name="display_name" required maxLength={60} autoComplete="name" className={inputClass} />
            </label>
          )}
          <label className={labelClass}>
            Email
            <input name="email" type="email" required autoComplete="email" className={inputClass} />
          </label>
          <label className={labelClass}>
            Password
            <input
              name="password"
              type="password"
              required
              minLength={mode === "signup" ? 8 : undefined}
              autoComplete={mode === "signup" ? "new-password" : "current-password"}
              className={inputClass}
            />
          </label>
          <button className={buttonClass}>{mode === "signup" ? "Create account" : "Sign in"}</button>
        </form>
      )}

      <div className="flex flex-col gap-1 text-sm text-zinc-600 dark:text-zinc-400">
        {mode !== "signin" && <Link href="/login" className="underline">Back to sign in</Link>}
        {mode !== "signup" && <Link href="/login?mode=signup" className="underline">New here? Create an account</Link>}
        {mode === "signin" && <Link href="/login?mode=reset" className="underline">Forgot your password?</Link>}
      </div>
    </AuthCard>
  );
}

