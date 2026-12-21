import { NextResponse, type NextRequest } from "next/server";

import { createClient } from "@/lib/supabase/server";

function getSafeNextPath(value: string | null): string {
  if (
    value &&
    value.startsWith("/") &&
    !value.startsWith("//") &&
    !value.includes("\\") &&
    !/[\u0000-\u001f]/.test(value)
  ) {
    return value;
  }

  return "/profile";
}

function redirectToLogin(
  request: NextRequest,
  error: "auth" | "account-deletion",
) {
  return NextResponse.redirect(
    new URL(`/login?error=${error}`, request.url),
  );
}

export async function GET(request: NextRequest) {
  const code = request.nextUrl.searchParams.get("code");
  const nextPath = getSafeNextPath(
    request.nextUrl.searchParams.get("next"),
  );

  if (!code) {
    return redirectToLogin(request, "auth");
  }

  let supabase: Awaited<ReturnType<typeof createClient>> | undefined;

  try {
    supabase = await createClient();

    const { error: exchangeError } =
      await supabase.auth.exchangeCodeForSession(code);

    if (exchangeError) {
      return redirectToLogin(request, "auth");
    }

    // Callback authentication must not silently cancel a pending deletion.
    // Password sign-in is the explicit cancellation path.
    const { data: isActive, error: statusError } =
      await supabase.rpc("is_account_active");

    if (statusError || isActive !== true) {
      try {
        await supabase.auth.signOut();
      } catch {
        // The proxy also blocks pending accounts if local sign-out fails.
      }

      return redirectToLogin(
        request,
        statusError ? "auth" : "account-deletion",
      );
    }

    return NextResponse.redirect(new URL(nextPath, request.url));
  } catch {
    if (supabase) {
      try {
        await supabase.auth.signOut();
      } catch {
        // Fail closed even if session cleanup fails.
      }
    }

    return redirectToLogin(request, "auth");
  }
}
