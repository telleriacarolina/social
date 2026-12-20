import { createServerClient } from "@supabase/ssr";
import { NextResponse, type NextRequest } from "next/server";

const PUBLIC_PATHS = [
  "/",
  "/login",
  "/signup",
  "/forgot-password",
  "/auth/callback",
  "/account/deletion-pending",
  "/api/health",
  "/api/cron/account-deletions",
];

function isPublicPath(pathname: string): boolean {
  return PUBLIC_PATHS.some(
    (path) =>
      pathname === path ||
      (path !== "/" && pathname.startsWith(`${path}/`)),
  );
}

function copyCookies(
  source: NextResponse,
  destination: NextResponse,
): NextResponse {
  for (const cookie of source.cookies.getAll()) {
    destination.cookies.set(cookie);
  }

  return destination;
}

export async function proxy(request: NextRequest) {
  let supabaseResponse = NextResponse.next({ request });

  const pathname = request.nextUrl.pathname;
  const supabaseUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const supabaseKey = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;

  if (!supabaseUrl || !supabaseKey) {
    // Public routes remain accessible without Supabase configuration.
    if (isPublicPath(pathname)) {
      return supabaseResponse;
    }

    // Preserve local development and test behavior.
    if (process.env.NODE_ENV !== "production") {
      return supabaseResponse;
    }

    // Protected routes must fail closed in Production.
    return NextResponse.json(
      { error: "Account access could not be verified. Please try again." },
      { status: 503 },
    );
  }

  const supabase = createServerClient(supabaseUrl, supabaseKey, {
    cookies: {
      getAll() {
        return request.cookies.getAll();
      },
      setAll(cookiesToSet) {
        cookiesToSet.forEach(({ name, value }) => {
          request.cookies.set(name, value);
        });

        supabaseResponse = NextResponse.next({ request });

        cookiesToSet.forEach(({ name, value, options }) => {
          supabaseResponse.cookies.set(name, value, options);
        });
      },
    },
  });

  // Validate and refresh the session. Never authorize from a raw cookie.
  const { data: claimsData, error: claimsError } =
    await supabase.auth.getClaims();

  if (claimsError || !claimsData?.claims?.sub) {
    return supabaseResponse;
  }

  // A pending user must be able to reach the login page to authenticate
  // and cancel deletion before the deadline.
  if (isPublicPath(pathname)) {
    return supabaseResponse;
  }

  // This RPC derives the user ID from auth.uid(); no user ID is supplied
  // by the request. Its EXECUTE privilege is granted to authenticated only.
  const { data: isActive, error: accountStateError } =
    await supabase.rpc("is_account_active");

  if (accountStateError) {
    console.error("[proxy] Account-state verification failed.");

    const unavailable = NextResponse.json(
      { error: "Account access could not be verified. Please try again." },
      { status: 503 },
    );

    return copyCookies(supabaseResponse, unavailable);
  }

  if (isActive !== true) {
    const destination = request.nextUrl.clone();
    destination.pathname = "/account/deletion-pending";
    destination.search = "";

    const redirectResponse = NextResponse.redirect(destination);

    return copyCookies(supabaseResponse, redirectResponse);
  }

  return supabaseResponse;
}

export const config = {
  matcher: [
    "/((?!_next/static|_next/image|favicon.ico|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)",
  ],
};
