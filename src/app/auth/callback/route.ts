import { NextResponse, type NextRequest } from "next/server";
import { createClient } from "@/lib/supabase/server";

// Where links in Supabase emails (confirm account, reset password) land.
// Swaps the one-time code in the link for a signed-in session.
export async function GET(request: NextRequest) {
  const { searchParams, origin } = request.nextUrl;
  const code = searchParams.get("code");
  const next = searchParams.get("next");
  // Only allow redirects within this site.
  const destination = next && next.startsWith("/") && !next.startsWith("//") ? next : "/";

  if (code) {
    const supabase = await createClient();
    const { error } = await supabase.auth.exchangeCodeForSession(code);
    if (!error) return NextResponse.redirect(new URL(destination, origin));
  }

  const failed = new URL("/login", origin);
  failed.searchParams.set("error", "That link has expired or was already used. Please try again.");
  return NextResponse.redirect(failed);
}
