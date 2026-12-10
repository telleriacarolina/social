import { beforeEach, describe, expect, it, vi } from "vitest";

const { createClientMock } = vi.hoisted(() => ({
  createClientMock: vi.fn(),
}));

vi.mock("@/lib/supabase/server", () => ({
  createClient: createClientMock,
}));

import { changeEmailAction } from "@/app/auth/change-email-actions";

const USER_ID = "authenticated-user-id";
const CURRENT_EMAIL = "current@example.com";
const NEW_EMAIL = "new@example.com";
const CURRENT_PASSWORD = "CurrentPassword123!";

function createForm(
  options: {
    currentPassword?: string;
    newEmail?: string;
    confirmEmail?: string;
  } = {},
) {
  const formData = new FormData();

  formData.set(
    "currentPassword",
    options.currentPassword ?? CURRENT_PASSWORD,
  );
  formData.set("newEmail", options.newEmail ?? NEW_EMAIL);
  formData.set("confirmEmail", options.confirmEmail ?? NEW_EMAIL);

  return formData;
}

function createClient(options: {
  claimsSub?: string | null;
  claimsError?: Error | null;
  userId?: string | null;
  userEmail?: string | null;
  userError?: Error | null;
  passwordUserId?: string | null;
  passwordError?: Error | null;
  updateError?: Error | null;
} = {}) {
  const {
    claimsSub = USER_ID,
    claimsError = null,
    userId = USER_ID,
    userEmail = CURRENT_EMAIL,
    userError = null,
    passwordUserId = USER_ID,
    passwordError = null,
    updateError = null,
  } = options;

  const getClaimsMock = vi.fn().mockResolvedValue({
    data: {
      claims: claimsSub ? { sub: claimsSub } : null,
    },
    error: claimsError,
  });

  const getUserMock = vi.fn().mockResolvedValue({
    data: {
      user: userId
        ? {
            id: userId,
            email: userEmail,
          }
        : null,
    },
    error: userError,
  });

  const signInWithPasswordMock = vi.fn().mockResolvedValue({
    data: {
      user: passwordUserId ? { id: passwordUserId } : null,
    },
    error: passwordError,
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
  });

  return {
    getClaimsMock,
    getUserMock,
    signInWithPasswordMock,
    updateUserMock,
  };
}

describe("changeEmailAction", () => {
  beforeEach(() => {
    vi.clearAllMocks();

    delete process.env.VERCEL_ENV;
    delete process.env.VERCEL_URL;

    process.env.NEXT_PUBLIC_APP_URL = "https://social.example.com";
  });

  it("requests email change after verifying current password and user identity", async () => {
    const { signInWithPasswordMock, updateUserMock } = createClient();

    const result = await changeEmailAction({}, createForm());

    expect(result.message).toContain(
      "Your account email will not change until Supabase verifies it.",
    );

    expect(signInWithPasswordMock).toHaveBeenCalledWith({
      email: CURRENT_EMAIL,
      password: CURRENT_PASSWORD,
    });

    expect(updateUserMock).toHaveBeenCalledWith(
      { email: NEW_EMAIL },
      {
        emailRedirectTo:
          "https://social.example.com/auth/callback?next=/profile?email=confirmation",
      },
    );
  });

  it("uses the current Vercel Preview deployment for the verification callback", async () => {
    process.env.VERCEL_ENV = "preview";
    process.env.VERCEL_URL =
      "social-git-feat-password-chan-a23ee6-telleriacarolinas-projects.vercel.app";

    const { updateUserMock } = createClient();

    await changeEmailAction({}, createForm());

    expect(updateUserMock).toHaveBeenCalledWith(
      { email: NEW_EMAIL },
      {
        emailRedirectTo:
          "https://social-git-feat-password-chan-a23ee6-telleriacarolinas-projects.vercel.app/auth/callback?next=/profile?email=confirmation",
      },
    );
  });

  it("continues using the configured app URL in Production", async () => {
    process.env.VERCEL_ENV = "production";
    process.env.VERCEL_URL =
      "social-git-feat-password-chan-a23ee6-telleriacarolinas-projects.vercel.app";

    const { updateUserMock } = createClient();

    await changeEmailAction({}, createForm());

    expect(updateUserMock).toHaveBeenCalledWith(
      { email: NEW_EMAIL },
      {
        emailRedirectTo:
          "https://social.example.com/auth/callback?next=/profile?email=confirmation",
      },
    );
  });

  it("rejects invalid session claims before password verification", async () => {
    const { signInWithPasswordMock, updateUserMock } = createClient({
      claimsSub: null,
      claimsError: new Error("Invalid session"),
    });

    const result = await changeEmailAction({}, createForm());

    expect(result.error).toContain("session is invalid");
    expect(signInWithPasswordMock).not.toHaveBeenCalled();
    expect(updateUserMock).not.toHaveBeenCalled();
  });

  it("rejects a user lookup that does not match the session", async () => {
    const { signInWithPasswordMock, updateUserMock } = createClient({
      userId: "different-user-id",
    });

    const result = await changeEmailAction({}, createForm());

    expect(result.error).toContain("verify your account");
    expect(signInWithPasswordMock).not.toHaveBeenCalled();
    expect(updateUserMock).not.toHaveBeenCalled();
  });

  it("rejects a password-authenticated user that differs from the session", async () => {
    const { updateUserMock } = createClient({
      passwordUserId: "different-user-id",
    });

    const result = await changeEmailAction({}, createForm());

    expect(result.error).toBe(
      "Unable to verify your current password.",
    );
    expect(updateUserMock).not.toHaveBeenCalled();
  });

  it("does not update the email when current password verification fails", async () => {
    const { updateUserMock } = createClient({
      passwordError: new Error("Invalid credentials"),
    });

    const result = await changeEmailAction({}, createForm());

    expect(result.error).toBe(
      "Unable to verify your current password.",
    );
    expect(updateUserMock).not.toHaveBeenCalled();
  });

  it("rejects mismatched email addresses without contacting Supabase", async () => {
    const result = await changeEmailAction(
      {},
      createForm({ confirmEmail: "other@example.com" }),
    );

    expect(result.error).toBe("The email addresses do not match.");
    expect(createClientMock).not.toHaveBeenCalled();
  });

  it("rejects the current email address", async () => {
    createClient();

    const result = await changeEmailAction(
      {},
      createForm({
        newEmail: CURRENT_EMAIL,
        confirmEmail: CURRENT_EMAIL,
      }),
    );

    expect(result.error).toContain(
      "different from your current one",
    );
  });

  it("maps the database email-change rate limit errors safely", async () => {
    createClient({
      updateError: new Error("EMAIL_CHANGE_LIMIT_24H"),
    });

    const result = await changeEmailAction({}, createForm());

    expect(result.error).toBe(
      "You have reached the email-change limit for the last 24 hours.",
    );
  });

  it("returns a safe error if Supabase update fails", async () => {
    createClient({
      updateError: new Error("Provider error with sensitive details"),
    });

    const result = await changeEmailAction({}, createForm());

    expect(result.error).toBe(
      "Unable to request an email change. Check your details and try again.",
    );
    expect(result.error).not.toContain("sensitive");
  });
});
