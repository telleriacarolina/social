"use server";

import { redirect } from "next/navigation";

import { getAppUrl } from "@/lib/app-url";
import { sendEmail } from "@/lib/email";
import { createClient } from "@/lib/supabase/server";

export type AuthActionState = {
  error?: string;
  message?: string;
};

function getFormValue(formData: FormData, name: string): string {
  const value = formData.get(name);
  return typeof value === "string" ? value : "";
}

function logAuthError(operation: string, error: unknown): void {
  const details =
    typeof error === "object" && error !== null
      ? (error as {
          name?: unknown;
          message?: unknown;
          code?: unknown;
          status?: unknown;
        })
      : {};

  let message =
    typeof details.message === "string" ? details.message : "Unknown error";

  for (const secret of [
    process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY,
    process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY,
    process.env.SUPABASE_SERVICE_ROLE_KEY,
    process.env.SUPABASE_SECRET_KEY,
    process.env.SUPABASE_JWT_SECRET,
  ]) {
    if (secret) message = message.split(secret).join("[REDACTED]");
  }

  message = message
    .replace(/Bearer\s+\S+/gi, "Bearer [REDACTED]")
    .replace(
      /\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b/g,
      "[REDACTED_TOKEN]",
    )
    .replace(/\bsb_(?:secret|publishable)_[A-Za-z0-9_-]+\b/g, "[REDACTED_KEY]");

  console.error("[auth] action failed", {
    operation,
    name: typeof details.name === "string" ? details.name : "Error",
    message,
    code: typeof details.code === "string" ? details.code : undefined,
    status: typeof details.status === "number" ? details.status : undefined,
  });
}

function getSafeNextPath(value: string): string {
  if (
    value.startsWith("/") &&
    !value.startsWith("//") &&
    !value.includes("\\") &&
    !/[\u0000-\u001f]/.test(value)
  ) {
    return value;
  }

  return "/profile";
}

export async function signInAction(
  _previousState: AuthActionState,
  formData: FormData,
): Promise<AuthActionState> {
  const email = getFormValue(formData, "email").trim().toLowerCase();
  const password = getFormValue(formData, "password");
  const nextPath = getSafeNextPath(getFormValue(formData, "next"));

  if (!email || !password) {
    return { error: "Enter your email address and password." };
  }

  try {
    const supabase = await createClient();

    const { error } = await supabase.auth.signInWithPassword({
      email,
      password,
    });

    if (error) {
      logAuthError("signIn", error);
      return {
        error: "Unable to sign in. Check your details and try again.",
      };
    }
  } catch (error) {
    logAuthError("signIn", error);
    return {
      error: "Sign-in is temporarily unavailable. Please try again.",
    };
  }

  redirect(nextPath);
}

export async function signUpAction(
  _previousState: AuthActionState,
  formData: FormData,
): Promise<AuthActionState> {
  const email = getFormValue(formData, "email").trim().toLowerCase();
  const password = getFormValue(formData, "password");

  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return { error: "Enter a valid email address." };
  }

  if (password.length < 8) {
    return { error: "Your password must be at least 8 characters." };
  }

  let hasSession = false;

  try {
    const appUrl = getAppUrl();
    const supabase = await createClient();

    const { data, error } = await supabase.auth.signUp({
      email,
      password,
      options: {
        emailRedirectTo: `${appUrl}/auth/callback?next=/profile`,
      },
    });

    if (error) {
      logAuthError("signUp", error);

      return {
        error: "Unable to create your account. Please try again.",
      };
    }

    hasSession = Boolean(data.session);
  } catch (error) {
    logAuthError("signUp", error);

    return {
      error: "Account creation is temporarily unavailable. Please try again.",
    };
  }

  if (hasSession) {
    redirect("/profile");
  }

  return {
    message:
      "Your signup request has been received. If confirmation is required, check your email for a link to activate your account.",
  };
}

export async function requestPasswordResetAction(
  _previousState: AuthActionState,
  formData: FormData,
): Promise<AuthActionState> {
  const email = getFormValue(formData, "email").trim().toLowerCase();

  if (!email || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) {
    return { error: "Enter a valid email address." };
  }

  try {
    const appUrl = getAppUrl();
    const supabase = await createClient();

    const { error } = await supabase.auth.resetPasswordForEmail(email, {
      redirectTo: `${appUrl}/auth/callback?next=/auth/update-password`,
    });

    if (error) {
      return {
        error: "Unable to send the reset email. Please try again.",
      };
    }

    return {
      message:
        "If an account exists for that address, a password-reset email will be sent.",
    };
  } catch {
    return {
      error: "Password reset is temporarily unavailable. Please try again.",
    };
  }
}

function getSafeCurrentPasswordError(error: unknown): string | null {
  if (typeof error !== "object" || error === null) {
    return null;
  }

  const code = (error as { code?: unknown }).code;

  switch (code) {
    case "current_password_required":
      return "Enter your current password to change it.";

    case "current_password_invalid":
      return "Your current password is incorrect.";

    default:
      return null;
  }
}

function getSafePasswordChangeLimitMessage(
  limitCode: unknown,
): string | null {
  switch (limitCode) {
    case "PASSWORD_CHANGE_LIMIT_24H":
      return "You have reached the password-change limit for the last 24 hours.";

    case "PASSWORD_CHANGE_LIMIT_14D":
      return "You have reached the password-change limit for the last 14 days.";

    case "PASSWORD_CHANGE_LIMIT_31D":
      return "You have reached the password-change limit for the last 31 days.";

    default:
      return null;
  }
}

export async function updatePasswordAction(
  _previousState: AuthActionState,
  formData: FormData,
): Promise<AuthActionState> {
  const password = getFormValue(formData, "password");
  const confirmation = getFormValue(formData, "confirmPassword");
  const currentPassword = getFormValue(formData, "currentPassword");

  if (password.length < 8) {
    return { error: "Your password must be at least 8 characters." };
  }

  if (password !== confirmation) {
    return { error: "The passwords do not match." };
  }

  try {
    const supabase = await createClient();

    const { data: claimsData, error: claimsError } =
      await supabase.auth.getClaims();

    if (claimsError || !claimsData?.claims) {
      return {
        error:
          "Your reset session is invalid or expired. Request another link.",
      };
    }

    // This lookup is informational only. The database trigger remains the
    // authoritative check and protects concurrent password updates.
    const getPasswordChangeLimitMessage =
      async (): Promise<string | null> => {
        try {
          const { data, error } = await supabase.rpc(
            "get_current_password_change_limit",
          );

          if (error) {
            return null;
          }

          return getSafePasswordChangeLimitMessage(data);
        } catch {
          return null;
        }
      };

    // Avoid attempting an update when the caller is already over a limit.
    // If this lookup fails, continue: the database trigger still enforces it.
    const preflightLimitMessage =
      await getPasswordChangeLimitMessage();

    if (preflightLimitMessage) {
      return { error: preflightLimitMessage };
    }

    let accountEmail: string | undefined;

    try {
      const { data: userData, error: userError } =
        await supabase.auth.getUser();

      if (!userError) {
        accountEmail = userData.user?.email;
      }
    } catch {
      // A user lookup failure must not block a valid password update.
    }

    const { error } = await supabase.auth.updateUser({
      password,
      ...(currentPassword
        ? { current_password: currentPassword }
        : {}),
    });

    if (error) {
      const currentPasswordMessage =
        getSafeCurrentPasswordError(error);

      if (currentPasswordMessage) {
        return { error: currentPasswordMessage };
      }

      // Supabase Auth may wrap the database trigger exception in a generic
      // Auth error. Recheck the caller's status through the scoped RPC.
      const limitMessage = await getPasswordChangeLimitMessage();

      return {
        error:
          limitMessage ??
          "Unable to update your password. Please try again.",
      };
    }

    // Notification delivery is best-effort and cannot undo a password change.
    if (accountEmail) {
      try {
        await sendEmail({
          to: accountEmail,
          subject: "Your password was changed",
          text:
            "The password for your Social account was changed. " +
            "If you made this change, no further action is needed. " +
            "If you did not change your password, visit the sign-in page " +
            "and use the password reset option to secure your account.",
        });
      } catch {
        console.error(
          "[auth] password-change notification delivery failed",
        );
      }
    }
  } catch {
    return {
      error: "Password update is temporarily unavailable. Please try again.",
    };
  }

  redirect("/profile?password=updated");
}

export async function signOutAction(): Promise<void> {
  let signOutFailed = false;

  try {
    const supabase = await createClient();
    const { error } = await supabase.auth.signOut();
    signOutFailed = Boolean(error);
  } catch {
    signOutFailed = true;
  }

  if (signOutFailed) {
    redirect("/login?error=signout");
  }

  redirect("/");
}