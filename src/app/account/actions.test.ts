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

vi.mock("next/navigation", () => ({
  redirect: redirectMock,
}));

import {
  requestAccountDeletionAction,
} from "@/app/account/actions";

const USER_ID = "user-123";
const USER_EMAIL = "person@example.com";

function makeForm(
  password = "CurrentPassword123!",
): FormData {
  const form = new FormData();

  form.set("currentPassword", password);
  form.set("confirmDeletion", "on");

  return form;
}

function configureAuthenticatedUser() {
  const signInWithPasswordMock = vi.fn().mockResolvedValue({
    data: {
      user: { id: USER_ID },
      session: {
        user: { id: USER_ID },
      },
    },
    error: null,
  });

  createClientMock.mockResolvedValue({
    auth: {
      getUser: vi.fn().mockResolvedValue({
        data: {
          user: {
            id: USER_ID,
            email: USER_EMAIL,
          },
        },
        error: null,
      }),
      signInWithPassword: signInWithPasswordMock,
    },
  });

  return signInWithPasswordMock;
}

describe("requestAccountDeletionAction", () => {
  beforeEach(() => {
    vi.clearAllMocks();

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });
  });

  it("requires the current password", async () => {
    const form = makeForm("");
    form.delete("currentPassword");

    await expect(
      requestAccountDeletionAction(form),
    ).rejects.toThrow("NEXT_REDIRECT:/account?error=missing-password");

    expect(createClientMock).not.toHaveBeenCalled();
  });

  it("requires explicit deletion confirmation", async () => {
    const form = makeForm();
    form.delete("confirmDeletion");

    await expect(
      requestAccountDeletionAction(form),
    ).rejects.toThrow(
      "NEXT_REDIRECT:/account?error=confirmation-required",
    );

    expect(createClientMock).not.toHaveBeenCalled();
  });

  it("requires an authenticated user", async () => {
    createClientMock.mockResolvedValue({
      auth: {
        getUser: vi.fn().mockResolvedValue({
          data: { user: null },
          error: null,
        }),
      },
    });

    await expect(
      requestAccountDeletionAction(makeForm()),
    ).rejects.toThrow("NEXT_REDIRECT:/login?next=/account");

    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects an invalid current password", async () => {
    const signInWithPasswordMock = vi.fn().mockResolvedValue({
      data: {
        user: null,
        session: null,
      },
      error: new Error("Invalid login credentials"),
    });

    createClientMock.mockResolvedValue({
      auth: {
        getUser: vi.fn().mockResolvedValue({
          data: {
            user: {
              id: USER_ID,
              email: USER_EMAIL,
            },
          },
          error: null,
        }),
        signInWithPassword: signInWithPasswordMock,
      },
    });

    await expect(
      requestAccountDeletionAction(makeForm()),
    ).rejects.toThrow(
      "NEXT_REDIRECT:/account?error=invalid-password",
    );

    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects authentication for a different user", async () => {
    createClientMock.mockResolvedValue({
      auth: {
        getUser: vi.fn().mockResolvedValue({
          data: {
            user: {
              id: USER_ID,
              email: USER_EMAIL,
            },
          },
          error: null,
        }),
        signInWithPassword: vi.fn().mockResolvedValue({
          data: {
            user: { id: "different-user" },
            session: {
              user: { id: "different-user" },
            },
          },
          error: null,
        }),
      },
    });

    await expect(
      requestAccountDeletionAction(makeForm()),
    ).rejects.toThrow(
      "NEXT_REDIRECT:/account?error=invalid-password",
    );

    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("uses the authenticated user ID and schedules deletion", async () => {
    const signInWithPasswordMock = configureAuthenticatedUser();

    const rpcMock = vi.fn().mockResolvedValue({
      data: "2027-01-17T12:00:00.000Z",
      error: null,
    });

    createAdminClientMock.mockReturnValue({
      rpc: rpcMock,
    });

    const form = makeForm();

    // A submitted ID must never determine the deletion target.
    form.set("userId", "attacker-controlled-id");

    await expect(
      requestAccountDeletionAction(form),
    ).rejects.toThrow(
      "NEXT_REDIRECT:/account/deletion-pending",
    );

    expect(signInWithPasswordMock).toHaveBeenCalledWith({
      email: USER_EMAIL,
      password: "CurrentPassword123!",
    });

    expect(rpcMock).toHaveBeenCalledWith(
      "request_account_deletion",
      {
        p_user_id: USER_ID,
      },
    );
  });

  it("does not report success when the database RPC fails", async () => {
    configureAuthenticatedUser();

    const rpcMock = vi.fn().mockResolvedValue({
      data: null,
      error: new Error("Database failure"),
    });

    createAdminClientMock.mockReturnValue({
      rpc: rpcMock,
    });

    await expect(
      requestAccountDeletionAction(makeForm()),
    ).rejects.toThrow(
      "NEXT_REDIRECT:/account?error=request-failed",
    );
  });
});
