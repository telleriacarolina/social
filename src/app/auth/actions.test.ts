import { beforeEach, describe, expect, it, vi } from "vitest";

const {
  createClientMock,
  createAdminClientMock,
  redirectMock,
  sendEmailMock,
} = vi.hoisted(() => ({
  createClientMock: vi.fn(),
  createAdminClientMock: vi.fn(),
  redirectMock: vi.fn(),
  sendEmailMock: vi.fn(),
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: createClientMock,
}));

vi.mock("@/lib/supabase/admin", () => ({
  createAdminClient: createAdminClientMock,
}));

vi.mock("@/lib/email", () => ({
  sendEmail: sendEmailMock,
}));

vi.mock("next/navigation", () => ({
  redirect: redirectMock,
}));

import {
  signOutAction,
  signUpAction,
  updatePasswordAction,
} from "@/app/auth/actions";

describe("signOutAction", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it("redirects to the home page after signing out", async () => {
    createClientMock.mockResolvedValue({
      auth: {
        signOut: vi.fn().mockResolvedValue({ error: null }),
      },
    });

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });

    await expect(signOutAction()).rejects.toThrow("NEXT_REDIRECT:/");
  });

  it("redirects to login with an error when sign out fails", async () => {
    createClientMock.mockResolvedValue({
      auth: {
        signOut: vi.fn().mockResolvedValue({
          error: new Error("Sign out failed"),
        }),
      },
    });

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });

    await expect(signOutAction()).rejects.toThrow(
      "NEXT_REDIRECT:/login?error=signout",
    );
  });

  it("redirects to login when sign out throws", async () => {
    createClientMock.mockRejectedValue(new Error("Network failure"));

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });

    await expect(signOutAction()).rejects.toThrow(
      "NEXT_REDIRECT:/login?error=signout",
    );
  });
});

describe("signUpAction", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    process.env.NEXT_PUBLIC_APP_URL = "https://social.example.com";

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });
  });

  it("rejects non-HTTP(S) localhost URLs before contacting Supabase", async () => {
    process.env.NEXT_PUBLIC_APP_URL = "ftp://localhost";

    const formData = new FormData();
    formData.set("email", "new@example.com");
    formData.set("password", "StrongPassword123!");

    const result = await signUpAction({}, formData);

    expect(result.error).toBe(
      "Account creation is temporarily unavailable. Please try again.",
    );
    expect(createClientMock).not.toHaveBeenCalled();
  });

  it("allows HTTP only for the loopback development host", async () => {
    process.env.NEXT_PUBLIC_APP_URL = "http://127.0.0.1:3000";
    const signUpMock = vi.fn().mockResolvedValue({
      data: { user: null, session: null },
      error: null,
    });
    createClientMock.mockResolvedValue({ auth: { signUp: signUpMock } });

    const formData = new FormData();
    formData.set("email", "new@example.com");
    formData.set("password", "StrongPassword123!");

    await signUpAction({}, formData);

    expect(signUpMock).toHaveBeenCalledWith({
      email: "new@example.com",
      password: "StrongPassword123!",
      options: {
        emailRedirectTo: "http://127.0.0.1:3000/auth/callback?next=/profile",
      },
    });
  });

  it("rejects application URLs containing embedded credentials", async () => {
    process.env.NEXT_PUBLIC_APP_URL =
      "https://user:password@social.example.com";

    const formData = new FormData();
    formData.set("email", "new@example.com");
    formData.set("password", "StrongPassword123!");

    const result = await signUpAction({}, formData);

    expect(result.error).toBe(
      "Account creation is temporarily unavailable. Please try again.",
    );
    expect(createClientMock).not.toHaveBeenCalled();
  });

  it("returns the same neutral response for new and already-registered emails", async () => {
    const signUpMock = vi
      .fn()
      .mockResolvedValueOnce({
        data: {
          user: {
            id: "new-user",
            identities: [{ id: "identity-1" }],
          },
          session: null,
        },
        error: null,
      })
      .mockResolvedValueOnce({
        data: {
          user: {
            id: "existing-user",
            identities: [],
          },
          session: null,
        },
        error: null,
      });

    createClientMock.mockResolvedValue({
      auth: {
        signUp: signUpMock,
      },
    });

    const newEmailForm = new FormData();
    newEmailForm.set("email", "new@example.com");
    newEmailForm.set("password", "StrongPassword123!");

    const existingEmailForm = new FormData();
    existingEmailForm.set("email", "existing@example.com");
    existingEmailForm.set("password", "StrongPassword123!");

    const newEmailResult = await signUpAction({}, newEmailForm);
    const existingEmailResult = await signUpAction({}, existingEmailForm);

    expect(newEmailResult).toEqual({
      message:
        "Your signup request has been received. If confirmation is required, check your email for a link to activate your account.",
    });

    expect(existingEmailResult).toEqual(newEmailResult);
    expect(signUpMock).toHaveBeenCalledTimes(2);
  });

  it("redirects to the profile when signup returns a session", async () => {
    createClientMock.mockResolvedValue({
      auth: {
        signUp: vi.fn().mockResolvedValue({
          data: {
            user: { id: "new-user" },
            session: { access_token: "test-token" },
          },
          error: null,
        }),
      },
    });

    const formData = new FormData();
    formData.set("email", "new@example.com");
    formData.set("password", "StrongPassword123!");

    await expect(signUpAction({}, formData)).rejects.toThrow(
      "NEXT_REDIRECT:/profile",
    );
  });

  it("returns a safe error when Supabase rejects signup", async () => {
    createClientMock.mockResolvedValue({
      auth: {
        signUp: vi.fn().mockResolvedValue({
          data: { user: null, session: null },
          error: new Error("Signup failed"),
        }),
      },
    });

    const formData = new FormData();
    formData.set("email", "new@example.com");
    formData.set("password", "StrongPassword123!");

    const result = await signUpAction({}, formData);

    expect(result.error).toBe(
      "Unable to create your account. Please try again.",
    );
  });
});

describe("updatePasswordAction", () => {
  const accountEmail = "authenticated-account@example.com";

  function createPasswordUpdateClient(
    options: {
      email?: string | undefined;
      updateError?: Error | null;
      userError?: Error | null;
      signInError?: Error | null;
      signInUserId?: string;
      signInSessionUserId?: string;
      claims?: {
        sub?: string;
        amr?: Array<{ method: string }>;
      };
      rpcResponses?: Array<{
        data: unknown;
        error: Error | null;
      }>;
    } = {},
  ) {
    const email = Object.prototype.hasOwnProperty.call(options, "email")
      ? options.email
      : accountEmail;

    const {
      updateError = null,
      userError = null,
      signInError = null,
      signInUserId = "authenticated-user-id",
      signInSessionUserId = "authenticated-user-id",
      claims = {
        sub: "authenticated-user-id",
        amr: [{ method: "recovery" }],
      },
    } = options;
    const rpcResponses = [...(options.rpcResponses ?? [])];

    const rpcMock = vi.fn().mockImplementation(async () => {
      return (
        rpcResponses.shift() ?? {
          data: null,
          error: null,
        }
      );
    });

    const getClaimsMock = vi.fn().mockResolvedValue({
      data: { claims },
      error: null,
    });

    const getUserMock = vi.fn().mockResolvedValue({
      data: {
        user: email ? { id: "authenticated-user-id", email } : null,
      },
      error: userError,
    });

    const signInWithPasswordMock = vi.fn().mockResolvedValue({
      data: {
        user: signInUserId ? { id: signInUserId } : null,
        session: signInSessionUserId
          ? {
              user: { id: signInSessionUserId },
            }
          : null,
      },
      error: signInError,
    });

    const updateUserMock = vi.fn().mockResolvedValue({
      error: updateError,
    });

    createClientMock.mockResolvedValue({
      auth: {
        getClaims: getClaimsMock,
        getUser: getUserMock,
        signInWithPassword: signInWithPasswordMock,
        updateUser: updateUserMock,
      },
      rpc: rpcMock,
    });

    return {
      getClaimsMock,
      getUserMock,
      signInWithPasswordMock,
      updateUserMock,
      rpcMock,
    };
  }

  function createPasswordForm(
    password = "NewStrongPassword123!",
    confirmation = password,
    currentPassword?: string,
  ) {
    const formData = new FormData();
    formData.set("password", password);
    formData.set("confirmPassword", confirmation);

    if (currentPassword !== undefined) {
      formData.set("currentPassword", currentPassword);
    }

    return formData;
  }

  beforeEach(() => {
    vi.clearAllMocks();

    redirectMock.mockImplementation((path: string) => {
      throw new Error(`NEXT_REDIRECT:${path}`);
    });

    sendEmailMock.mockResolvedValue(undefined);
  });

  it("sends a notification to the authenticated account email after a successful update", async () => {
    const { getClaimsMock, getUserMock, updateUserMock } =
      createPasswordUpdateClient();

    await expect(
      updatePasswordAction({}, createPasswordForm()),
    ).rejects.toThrow("NEXT_REDIRECT:/profile?password=updated");

    expect(getClaimsMock).toHaveBeenCalledOnce();
    expect(getUserMock).toHaveBeenCalledOnce();
    expect(updateUserMock).toHaveBeenCalledWith({
      password: "NewStrongPassword123!",
      current_password: undefined,
    });

    expect(sendEmailMock).toHaveBeenCalledOnce();
    expect(sendEmailMock).toHaveBeenCalledWith({
      to: accountEmail,
      subject: "Your password was changed",
      text: expect.stringContaining(
        "The password for your Social account was changed.",
      ),
    });
  });

  it("reauthenticates with the supplied current password before updating", async () => {
    const { signInWithPasswordMock, updateUserMock } =
      createPasswordUpdateClient();

    await expect(
      updatePasswordAction(
        {},
        createPasswordForm(
          "NewStrongPassword123!",
          "NewStrongPassword123!",
          "ExistingPassword123!",
        ),
      ),
    ).rejects.toThrow("NEXT_REDIRECT:/profile?password=updated");

    expect(signInWithPasswordMock).toHaveBeenCalledWith({
      email: accountEmail,
      password: "ExistingPassword123!",
    });
    expect(updateUserMock).toHaveBeenCalledWith({
      password: "NewStrongPassword123!",
      current_password: "ExistingPassword123!",
    });
  });

  it("requires the current password for a non-recovery session", async () => {
    const { getUserMock, updateUserMock, rpcMock } =
      createPasswordUpdateClient({
        claims: {
          sub: "authenticated-user-id",
          amr: [{ method: "password" }],
        },
      });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(),
    );

    expect(result.error).toBe(
      "Enter your current password to change it.",
    );
    expect(rpcMock).not.toHaveBeenCalled();
    expect(getUserMock).not.toHaveBeenCalled();
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("returns a safe error when current-password reauthentication cannot start", async () => {
    const { signInWithPasswordMock, updateUserMock } =
      createPasswordUpdateClient({
        email: undefined,
      });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(
        "NewStrongPassword123!",
        "NewStrongPassword123!",
        "ExistingPassword123!",
      ),
    );

    expect(result.error).toBe(
      "Enter your current password to change it.",
    );
    expect(signInWithPasswordMock).not.toHaveBeenCalled();
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("returns a safe error when the current password is incorrect", async () => {
    const { signInWithPasswordMock, updateUserMock } =
      createPasswordUpdateClient({
        signInError: new Error("Invalid login credentials"),
      });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(
        "NewStrongPassword123!",
        "NewStrongPassword123!",
        "IncorrectPassword123!",
      ),
    );

    expect(result.error).toBe(
      "Your current password is incorrect.",
    );
    expect(signInWithPasswordMock).toHaveBeenCalledWith({
      email: accountEmail,
      password: "IncorrectPassword123!",
    });
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("returns a safe error when reauthentication does not return the same user", async () => {
    const { signInWithPasswordMock, updateUserMock } =
      createPasswordUpdateClient({
        signInUserId: "different-user-id",
      });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(
        "NewStrongPassword123!",
        "NewStrongPassword123!",
        "CurrentPassword123!",
      ),
    );

    expect(result.error).toBe(
      "Your current password is incorrect.",
    );
    expect(signInWithPasswordMock).toHaveBeenCalledOnce();
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("returns a safe error when claims and authenticated user do not match", async () => {
    const updateUserMock = vi.fn();

    createClientMock.mockResolvedValue({
      auth: {
        getClaims: vi.fn().mockResolvedValue({
          data: { claims: { sub: "expected-user-id" } },
          error: null,
        }),
        getUser: vi.fn().mockResolvedValue({
          data: {
            user: {
              id: "different-user-id",
              email: accountEmail,
            },
          },
          error: null,
        }),
        signInWithPassword: vi.fn(),
        updateUser: updateUserMock,
      },
      rpc: vi.fn().mockResolvedValue({
        data: null,
        error: null,
      }),
    });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(
        "AnotherStrongPassword123!",
        "AnotherStrongPassword123!",
        "CurrentPassword123!",
      ),
    );

    expect(result.error).toBe(
      "Enter your current password to change it.",
    );
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("does not use an email address supplied in form data", async () => {
    createPasswordUpdateClient();

    const formData = createPasswordForm();
    formData.set("email", "attacker-controlled@example.com");

    await expect(
      updatePasswordAction({}, formData),
    ).rejects.toThrow("NEXT_REDIRECT:/profile?password=updated");

    expect(sendEmailMock).toHaveBeenCalledWith(
      expect.objectContaining({ to: accountEmail }),
    );
    expect(sendEmailMock).not.toHaveBeenCalledWith(
      expect.objectContaining({ to: "attacker-controlled@example.com" }),
    );
  });

  it.each([
    {
      code: "PASSWORD_CHANGE_LIMIT_24H",
      expected:
        "You have reached the password-change limit for the last 24 hours.",
    },
    {
      code: "PASSWORD_CHANGE_LIMIT_14D",
      expected:
        "You have reached the password-change limit for the last 14 days.",
    },
    {
      code: "PASSWORD_CHANGE_LIMIT_31D",
      expected:
        "You have reached the password-change limit for the last 31 days.",
    },
  ])(
    "maps confirmed RPC limit $code after a generic Auth failure",
    async ({ code, expected }) => {
      const { updateUserMock, rpcMock } = createPasswordUpdateClient({
        updateError: new Error("Database error updating user"),
        rpcResponses: [
          { data: null, error: null },
          { data: code, error: null },
        ],
      });

      const result = await updatePasswordAction(
        {},
        createPasswordForm(),
      );

      expect(result.error).toBe(expected);
      expect(updateUserMock).toHaveBeenCalledOnce();
      expect(rpcMock).toHaveBeenCalledTimes(2);
      expect(rpcMock).toHaveBeenCalledWith(
        "get_current_password_change_limit",
      );
      expect(sendEmailMock).not.toHaveBeenCalled();
    },
  );

  it("rejects an already rate-limited password update before calling Auth", async () => {
    const { updateUserMock, rpcMock } = createPasswordUpdateClient({
      rpcResponses: [
        { data: "PASSWORD_CHANGE_LIMIT_24H", error: null },
      ],
    });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(),
    );

    expect(result.error).toBe(
      "You have reached the password-change limit for the last 24 hours.",
    );
    expect(rpcMock).toHaveBeenCalledOnce();
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("does not send a notification when the password update fails", async () => {
    const { updateUserMock } = createPasswordUpdateClient({
      updateError: new Error("Supabase update failed"),
    });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(),
    );

    expect(result.error).toBe(
      "Unable to update your password. Please try again.",
    );
    expect(updateUserMock).toHaveBeenCalledOnce();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("updates the password but skips notification when the account email is missing", async () => {
    const { updateUserMock } = createPasswordUpdateClient({
      email: undefined,
    });

    await expect(
      updatePasswordAction({}, createPasswordForm()),
    ).rejects.toThrow("NEXT_REDIRECT:/profile?password=updated");

    expect(updateUserMock).toHaveBeenCalledOnce();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("updates the password even when Supabase cannot retrieve the account email", async () => {
    const { updateUserMock } = createPasswordUpdateClient({
      userError: new Error("User lookup failed"),
    });

    await expect(
      updatePasswordAction({}, createPasswordForm()),
    ).rejects.toThrow("NEXT_REDIRECT:/profile?password=updated");

    expect(updateUserMock).toHaveBeenCalledOnce();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("does not fail the password change when email delivery fails", async () => {
    createPasswordUpdateClient();
    sendEmailMock.mockRejectedValue(
      new Error("Sensitive provider response and credentials"),
    );

    const consoleErrorSpy = vi
      .spyOn(console, "error")
      .mockImplementation(() => {});

    await expect(
      updatePasswordAction({}, createPasswordForm()),
    ).rejects.toThrow("NEXT_REDIRECT:/profile?password=updated");

    expect(sendEmailMock).toHaveBeenCalledOnce();
    expect(consoleErrorSpy).toHaveBeenCalledWith(
      "[auth] password-change notification delivery failed",
    );
    expect(consoleErrorSpy).not.toHaveBeenCalledWith(
      expect.stringContaining("Sensitive provider response"),
    );

    consoleErrorSpy.mockRestore();
  });

  it("does not update the password or send email without valid claims", async () => {
    const updateUserMock = vi.fn();
    const getUserMock = vi.fn();

    createClientMock.mockResolvedValue({
      auth: {
        getClaims: vi.fn().mockResolvedValue({
          data: { claims: null },
          error: new Error("Invalid session"),
        }),
        getUser: getUserMock,
        updateUser: updateUserMock,
      },
    });

    const result = await updatePasswordAction(
      {},
      createPasswordForm(),
    );

    expect(result.error).toBe(
      "Your reset session is invalid or expired. Request another link.",
    );
    expect(getUserMock).not.toHaveBeenCalled();
    expect(updateUserMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });

  it("rejects mismatched passwords without contacting Supabase or email", async () => {
    const result = await updatePasswordAction(
      {},
      createPasswordForm("NewStrongPassword123!", "DifferentPassword123!"),
    );

    expect(result.error).toBe("The passwords do not match.");
    expect(createClientMock).not.toHaveBeenCalled();
    expect(sendEmailMock).not.toHaveBeenCalled();
  });
});