import { beforeEach, describe, expect, it, vi } from "vitest";

const {
  createClientMock,
  createAdminClientMock,
  redirectMock,
} = vi.hoisted(() => ({
  createClientMock: vi.fn(),
  createAdminClientMock: vi.fn(),
  redirectMock: vi.fn(),
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: createClientMock,
}));

vi.mock("@/lib/supabase/admin", () => ({
  createAdminClient: createAdminClientMock,
}));

vi.mock("@/lib/email", () => ({
  sendEmail: vi.fn().mockResolvedValue(undefined),
}));

vi.mock("next/navigation", () => ({
  redirect: redirectMock,
}));

import { signInAction } from "@/app/auth/actions";

const USER_ID = "11111111-1111-4111-8111-111111111111";
const ACCESS_TOKEN = "test-access-token";

function createFormData(overrides: Record<string, string> = {}) {
  const formData = new FormData();

  formData.set("email", "person@example.com");
  formData.set("password", "CorrectPassword123!");
  formData.set("next", "/account");

  for (const [key, value] of Object.entries(overrides)) {
    formData.set(key, value);
  }

  return formData;
}

function createSignInMocks(options: {
  signInError?: Error | null;
  userId?: string;
  sessionUserId?: string;
  accessToken?: string;
  rpcData?: unknown;
  rpcError?: Error | null;
  rpcThrows?: Error;
  adminCreationThrows?: Error;
} = {}) {
  const signOutMock = vi.fn().mockResolvedValue({ error: null });

  const signInWithPasswordMock = vi.fn().mockResolvedValue({
    data: {
      user: options.userId === undefined
        ? { id: USER_ID }
        : { id: options.userId },
      session: {
        access_token: options.accessToken === undefined
          ? ACCESS_TOKEN
          : options.accessToken,
        user: {
          id: options.sessionUserId === undefined
            ? USER_ID
            : options.sessionUserId,
        },
      },
    },
    error: options.signInError ?? null,
  });

  const supabase = {
    auth: {
      signInWithPassword: signInWithPasswordMock,
      signOut: signOutMock,
    },
  };

  const rpcMock = vi.fn().mockImplementation(async () => {
    if (options.rpcThrows) {
      throw options.rpcThrows;
    }

    return {
      data: Object.prototype.hasOwnProperty.call(options, "rpcData")
        ? options.rpcData
        : "NOT_PENDING",
      error: options.rpcError ?? null,
    };
  });

  const globalSignOutMock = vi.fn().mockResolvedValue({ error: null });

  createClientMock.mockResolvedValue(supabase);

  if (options.adminCreationThrows) {
    createAdminClientMock.mockImplementation(() => {
      throw options.adminCreationThrows;
    });
  } else {
    createAdminClientMock.mockReturnValue({
      rpc: rpcMock,
      auth: {
        admin: {
          signOut: globalSignOutMock,
        },
      },
    });
  }

  return {
    supabase,
    signInWithPasswordMock,
    signOutMock,
    rpcMock,
    globalSignOutMock,
  };
}

describe("signInAction account-deletion handling", () => {
  beforeEach(() => {
    vi.clearAllMocks();

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });
  });

  it.each(["CANCELLED", "NOT_PENDING"])(
    "allows sign-in when cancellation returns %s",
    async (status) => {
      const mocks = createSignInMocks({ rpcData: status });

      await expect(
        signInAction({}, createFormData()),
      ).rejects.toThrow("NEXT_REDIRECT:/account");

      expect(mocks.signInWithPasswordMock).toHaveBeenCalledWith({
        email: "person@example.com",
        password: "CorrectPassword123!",
      });

      expect(mocks.rpcMock).toHaveBeenCalledOnce();
      expect(mocks.rpcMock).toHaveBeenCalledWith(
        "cancel_pending_account_deletion",
        { p_user_id: USER_ID },
      );

      expect(mocks.globalSignOutMock).not.toHaveBeenCalled();
      expect(mocks.signOutMock).not.toHaveBeenCalled();
    },
  );

  it.each(["PROCESSING", "EXPIRED", null, "UNEXPECTED"])(
    "rejects and revokes a session when cancellation returns %s",
    async (status) => {
      const mocks = createSignInMocks({ rpcData: status });

      const result = await signInAction({}, createFormData());

      expect(result.error).toBe(
        "This account is scheduled for deletion and can no longer be restored.",
      );

      expect(mocks.rpcMock).toHaveBeenCalledWith(
        "cancel_pending_account_deletion",
        { p_user_id: USER_ID },
      );

      expect(mocks.globalSignOutMock).toHaveBeenCalledWith(
        ACCESS_TOKEN,
        "global",
      );

      expect(mocks.signOutMock).toHaveBeenCalledOnce();
    },
  );

  it("rejects and revokes the session when the cancellation RPC returns an error", async () => {
    const mocks = createSignInMocks({
      rpcError: new Error("Private database error"),
    });

    const result = await signInAction({}, createFormData());

    expect(result.error).toBe(
      "Account access could not be verified. Please try again later.",
    );

    expect(mocks.globalSignOutMock).toHaveBeenCalledWith(
      ACCESS_TOKEN,
      "global",
    );
    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("rejects and revokes the session when the cancellation RPC throws", async () => {
    const mocks = createSignInMocks({
      rpcThrows: new Error("Private RPC exception"),
    });

    const result = await signInAction({}, createFormData());

    expect(result.error).toBe(
      "Sign-in is temporarily unavailable. Please try again.",
    );

    expect(mocks.globalSignOutMock).toHaveBeenCalledWith(
      ACCESS_TOKEN,
      "global",
    );
    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("clears the local session if admin-client creation fails", async () => {
    const mocks = createSignInMocks({
      adminCreationThrows: new Error("Admin client unavailable"),
    });

    const result = await signInAction({}, createFormData());

    expect(result.error).toBe(
      "Sign-in is temporarily unavailable. Please try again.",
    );

    expect(mocks.rpcMock).not.toHaveBeenCalled();
    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("rejects a missing access token and clears the local session", async () => {
    const mocks = createSignInMocks({ accessToken: "" });

    const result = await signInAction({}, createFormData());

    expect(result.error).toBe(
      "Unable to establish a valid session. Please try again.",
    );

    expect(mocks.rpcMock).not.toHaveBeenCalled();
    expect(mocks.signOutMock).toHaveBeenCalledOnce();
    expect(mocks.globalSignOutMock).not.toHaveBeenCalled();
  });

  it("rejects mismatched authenticated user and session IDs", async () => {
    const mocks = createSignInMocks({
      userId: USER_ID,
      sessionUserId: "22222222-2222-4222-8222-222222222222",
    });

    const result = await signInAction({}, createFormData());

    expect(result.error).toBe(
      "Unable to establish a valid session. Please try again.",
    );

    expect(mocks.rpcMock).not.toHaveBeenCalled();
    expect(mocks.globalSignOutMock).toHaveBeenCalledWith(
      ACCESS_TOKEN,
      "global",
    );
    expect(mocks.signOutMock).toHaveBeenCalledOnce();
  });

  it("does not call the deletion RPC when password authentication fails", async () => {
    const mocks = createSignInMocks({
      signInError: new Error("Invalid login credentials"),
    });

    const result = await signInAction({}, createFormData());

    expect(result.error).toBe(
      "Unable to sign in. Check your details and try again.",
    );

    expect(mocks.rpcMock).not.toHaveBeenCalled();
    expect(mocks.globalSignOutMock).not.toHaveBeenCalled();
    expect(mocks.signOutMock).not.toHaveBeenCalled();
  });

  it("does not accept a user ID supplied through form data", async () => {
    const mocks = createSignInMocks({ rpcData: "NOT_PENDING" });

    await expect(
      signInAction(
        {},
        createFormData({
          userId: "attacker-controlled-user-id",
        }),
      ),
    ).rejects.toThrow("NEXT_REDIRECT:/account");

    expect(mocks.rpcMock).toHaveBeenCalledWith(
      "cancel_pending_account_deletion",
      { p_user_id: USER_ID },
    );
  });
});
