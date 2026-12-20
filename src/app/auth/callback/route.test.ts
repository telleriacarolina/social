import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const { createClientMock } = vi.hoisted(() => ({
  createClientMock: vi.fn(),
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: createClientMock,
}));

import { GET } from "@/app/auth/callback/route";

function createRequest(path: string) {
  return new NextRequest(
    `https://social.example.com/auth/callback${path}`,
  );
}

function createCallbackClient(options: {
  exchangeError?: Error | null;
  active?: boolean;
  statusError?: Error | null;
  statusThrows?: Error;
} = {}) {
  const exchangeCodeForSessionMock = vi.fn().mockResolvedValue({
    data: { user: { id: "callback-user" }, session: {} },
    error: options.exchangeError ?? null,
  });

  const signOutMock = vi.fn().mockResolvedValue({ error: null });

  const rpcMock = vi.fn().mockImplementation(async () => {
    if (options.statusThrows) {
      throw options.statusThrows;
    }

    return {
      data: options.active ?? true,
      error: options.statusError ?? null,
    };
  });

  const client = {
    auth: {
      exchangeCodeForSession: exchangeCodeForSessionMock,
      signOut: signOutMock,
    },
    rpc: rpcMock,
  };

  createClientMock.mockResolvedValue(client);

  return {
    client,
    exchangeCodeForSessionMock,
    signOutMock,
    rpcMock,
  };
}

describe("auth callback account-deletion behavior", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it("redirects to login when the authorization code is missing", async () => {
    const response = await GET(createRequest(""));

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/login?error=auth",
    );

    expect(createClientMock).not.toHaveBeenCalled();
  });

  it("exchanges the code and redirects active accounts to the safe next path", async () => {
    const mocks = createCallbackClient({ active: true });

    const response = await GET(
      createRequest("?code=valid-code&next=%2Fauth%2Fupdate-password"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/auth/update-password",
    );

    expect(mocks.exchangeCodeForSessionMock).toHaveBeenCalledWith(
      "valid-code",
    );
    expect(mocks.rpcMock).toHaveBeenCalledWith("is_account_active");
    expect(mocks.signOutMock).not.toHaveBeenCalled();
  });

  it("rejects pending-deletion accounts and signs out the callback session", async () => {
    const mocks = createCallbackClient({ active: false });

    const response = await GET(
      createRequest("?code=valid-code&next=%2Fprofile"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/login?error=account-deletion",
    );

    expect(mocks.rpcMock).toHaveBeenCalledWith("is_account_active");
    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("fails closed and signs out when account-state verification returns an error", async () => {
    const mocks = createCallbackClient({
      active: true,
      statusError: new Error("Private database error"),
    });

    const response = await GET(createRequest("?code=valid-code"));

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/login?error=auth",
    );

    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("fails closed and signs out when account-state verification throws", async () => {
    const mocks = createCallbackClient({
      statusThrows: new Error("RPC unavailable"),
    });

    const response = await GET(createRequest("?code=valid-code"));

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/login?error=auth",
    );

    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("redirects to login when code exchange fails", async () => {
    const mocks = createCallbackClient({
      exchangeError: new Error("Invalid authorization code"),
    });

    const response = await GET(createRequest("?code=invalid-code"));

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/login?error=auth",
    );

    expect(mocks.rpcMock).not.toHaveBeenCalled();
    expect(mocks.signOutMock).not.toHaveBeenCalled();
  });

  it("rejects an unsafe external next URL", async () => {
    createCallbackClient({ active: true });

    const response = await GET(
      createRequest("?code=valid-code&next=https%3A%2F%2Fevil.example"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/profile",
    );
  });

  it("rejects protocol-relative next paths", async () => {
    createCallbackClient({ active: true });

    const response = await GET(
      createRequest("?code=valid-code&next=%2F%2Fevil.example"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/profile",
    );
  });

  it("fails closed when the Supabase client cannot be created", async () => {
    createClientMock.mockRejectedValue(
      new Error("Supabase configuration unavailable"),
    );

    const response = await GET(createRequest("?code=valid-code"));

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://social.example.com/login?error=auth",
    );
  });
});
