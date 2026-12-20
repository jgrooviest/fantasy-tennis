"use server";

import { headers } from "next/headers";
import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";

function field(formData: FormData, name: string) {
  const value = formData.get(name);
  return typeof value === "string" ? value.trim() : "";
}

async function siteOrigin() {
  const h = await headers();
  const host = h.get("x-forwarded-host") ?? h.get("host");
  const proto = h.get("x-forwarded-proto") ?? (host?.startsWith("localhost") ? "http" : "https");
  return `${proto}://${host}`;
}

function back(path: string, params: Record<string, string>): never {
  redirect(`${path}?${new URLSearchParams(params).toString()}`);
}

export async function signIn(formData: FormData) {
  const supabase = await createClient();
  const { error } = await supabase.auth.signInWithPassword({
    email: field(formData, "email"),
    password: formData.get("password")?.toString() ?? "",
  });
  if (error) back("/login", { error: "That email and password don't match. Try again." });
  redirect("/");
}

export async function signUp(formData: FormData) {
  const displayName = field(formData, "display_name");
  const password = formData.get("password")?.toString() ?? "";
  if (!displayName) back("/login", { mode: "signup", error: "Please add your name." });
  if (password.length < 8) {
    back("/login", { mode: "signup", error: "Passwords need at least 8 characters." });
  }

  const supabase = await createClient();
  const { data, error } = await supabase.auth.signUp({
    email: field(formData, "email"),
    password,
    options: {
      data: { display_name: displayName },
      emailRedirectTo: `${await siteOrigin()}/auth/callback`,
    },
  });
  if (error) back("/login", { mode: "signup", error: error.message });

  // With email confirmation on (the Supabase default), there is no session yet.
  if (!data.session) {
    back("/login", { message: "Check your email for a link to confirm your account." });
  }
  redirect("/");
}

export async function sendPasswordReset(formData: FormData) {
  const supabase = await createClient();
  await supabase.auth.resetPasswordForEmail(field(formData, "email"), {
    redirectTo: `${await siteOrigin()}/auth/callback?next=/update-password`,
  });
  // Same message either way, so the form doesn't reveal who has an account.
  back("/login", { message: "If that email has an account, a reset link is on its way." });
}

export async function updatePassword(formData: FormData) {
  const password = formData.get("password")?.toString() ?? "";
  if (password.length < 8) back("/update-password", { error: "Passwords need at least 8 characters." });

  const supabase = await createClient();
  const { error } = await supabase.auth.updateUser({ password });
  if (error) back("/update-password", { error: error.message });
  redirect("/");
}

export async function signOut() {
  const supabase = await createClient();
  await supabase.auth.signOut();
  redirect("/login");
}
