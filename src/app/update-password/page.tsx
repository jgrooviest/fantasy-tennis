import { Suspense } from "react";
import { redirect } from "next/navigation";
import { getCurrentUser } from "@/lib/supabase/server";
import { updatePassword } from "../login/actions";
import { AuthCard, Notice, buttonClass, inputClass, labelClass } from "../login/ui";

export default function UpdatePasswordPage({ searchParams }: PageProps<"/update-password">) {
  return (
    <Suspense>
      <UpdatePasswordForm searchParams={searchParams} />
    </Suspense>
  );
}

async function UpdatePasswordForm({ searchParams }: Pick<PageProps<"/update-password">, "searchParams">) {
  if (!(await getCurrentUser())) redirect("/login");
  const { error } = await searchParams;

  return (
    <AuthCard title="Choose a new password">
      <Notice error={typeof error === "string" ? error : undefined} />
      <form action={updatePassword} className="flex flex-col gap-4">
        <label className={labelClass}>
          New password
          <input name="password" type="password" required minLength={8} autoComplete="new-password" className={inputClass} />
        </label>
        <button className={buttonClass}>Save password</button>
      </form>
    </AuthCard>
  );
}

