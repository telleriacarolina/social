import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const { createServerClientMock } = vi.hoisted(() => ({
  createServerClientMock: vi.fn(),
}));

vi.mock("@supabase/ssr", () => ({
  createServerClient: createServerClientMock,
}));

import { proxy } from "@/proxy";

function makeRequest(path = "/profile") {
  return new NextRequest(`https://social.example.com${path}`);
}

function configureSupabase(
  options: {
    claims?: { sub?: string } | null;
    claimsError?: Error | null;
    active?: boolean | null;
    rpcError?: Error | null;
    refreshCookie?: boolean;
  } = {},
) {
  const {
    claims = { sub: "user-123" },
    claimsError = null,
    active = true,
    rpcError = null,
    refreshCookie = false,
  } = options;

  createServerClientMock.mockImplementation(
    (
      _url: string,
      _key: string,
      config: {
        cookies: {
          setAll: (
            cookies: Array<{
              name: string;
              value: string;
              options?: Record<string, unknown>;
            }>,
          ) => void;
        };
      },
    ) => {
      if (refreshCookie) {
        config.cookies.setAll([
          {
            name: "sb-test-token",
            value: "refreshed-token",
            options: { httpOnly: true, path: "/" },
          },
        ]);
      }

      return {
        auth: {
          getClaims: vi.fn().mockResolvedValue({
            data: { claims },
            error: claimsError,
          }),
        },
        rpc: vi.fn().mockResolvedValue({
          data: active,
          error: rpcError,
        }),
      };
    },
  );
}

describe("proxy account enforcement", () => {
  const originalUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const originalKey = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;

  beforeEach(() => {
    vi.clearAllMocks();

    process.env.NEXT_PUBLIC_SUPABASE_URL =
      "https://supabase.example.com";
    process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY =
      "test-publishable-key";
  });

  afterEach(() => {
    vi.unstubAllEnvs();

    if (originalUrl === undefined) {
      delete process.env.NEXT_PUBLIC_SUPABASE_URL;
    } else {
      process.env.NEXT_PUBLIC_SUPABASE_URL = originalUrl;
    }

    if (originalKey === undefined) {
      delete process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
    } else {
      process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY = originalKey;
    }
  });

  it("returns 503 for protected routes in Production when the Supabase URL is missing", async () => {
    vi.stubEnv("NODE_ENV", "production");
    delete process.env.NEXT_PUBLIC_SUPABASE_URL;

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(503);
    await expect(response.json()).resolves.toEqual({
      error: "Account access could not be verified. Please try again.",
    });
    expect(createServerClientMock).not.toHaveBeenCalled();
  });

  it("returns 503 for protected routes in Production when the publishable key is missing", async () => {
    vi.stubEnv("NODE_ENV", "production");
    delete process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(503);
    await expect(response.json()).resolves.toEqual({
      error: "Account access could not be verified. Please try again.",
    });
    expect(createServerClientMock).not.toHaveBeenCalled();
  });

  it("allows public routes in Production when Supabase configuration is missing", async () => {
    vi.stubEnv("NODE_ENV", "production");
    delete process.env.NEXT_PUBLIC_SUPABASE_URL;

    const response = await proxy(makeRequest("/login"));

    expect(response.status).toBe(200);
    expect(createServerClientMock).not.toHaveBeenCalled();
  });

  it("preserves local development behavior when Supabase configuration is missing", async () => {
    vi.stubEnv("NODE_ENV", "development");
    delete process.env.NEXT_PUBLIC_SUPABASE_URL;

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(200);
    expect(createServerClientMock).not.toHaveBeenCalled();
  });

  it("allows anonymous requests to continue", async () => {
    configureSupabase({ claims: null });

    const response = await proxy(makeRequest());

    expect(response.status).toBe(200);
  });

  it("allows requests when claims validation fails without treating the session as authenticated", async () => {
    configureSupabase({
      claims: null,
      claimsError: new Error("Invalid session"),
    });

    const response = await proxy(makeRequest());

    expect(response.status).toBe(200);
  });

  it("allows authenticated users with active accounts", async () => {
    configureSupabase({ active: true });

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(200);
    expect(response.headers.get("location")).toBeNull();
  });

  it("redirects pending accounts to the deletion-pending page", async () => {
    configureSupabase({ active: false });

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/account/deletion-pending",
    );
  });

  it("returns 503 when account-state verification fails", async () => {
    configureSupabase({
      active: null,
      rpcError: new Error("Database unavailable"),
    });

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(503);
    await expect(response.json()).resolves.toEqual({
      error: "Account access could not be verified. Please try again.",
    });
  });

  it("preserves refreshed cookies on a pending-account redirect", async () => {
    configureSupabase({
      active: false,
      refreshCookie: true,
    });

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(307);
    expect(response.cookies.get("sb-test-token")?.value).toBe(
      "refreshed-token",
    );
  });

  it("preserves refreshed cookies on an account-state error response", async () => {
    configureSupabase({
      rpcError: new Error("Database unavailable"),
      refreshCookie: true,
    });

    const response = await proxy(makeRequest("/profile"));

    expect(response.status).toBe(503);
    expect(response.cookies.get("sb-test-token")?.value).toBe(
      "refreshed-token",
    );
  });

  it.each([
    "/",
    "/login",
    "/signup",
    "/forgot-password",
    "/auth/callback",
    "/account/deletion-pending",
    "/api/health",
    "/api/cron/account-deletions",
  ])("does not run the account-state RPC for public path %s", async (path) => {
    configureSupabase({ active: false });

    const response = await proxy(makeRequest(path));

    expect(response.status).toBe(200);
  });
});
