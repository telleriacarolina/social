"use server";

import type { AuthActionState } from "@/app/auth/actions";
import { createClient } from "@/lib/supabase/server";

function getFormValue(formData: FormData, name: string): string {
  const value = formData.get(name);
  return typeof value === "string" ? value : "";
}

function getAppUrl(): string {
  // Use the deployment that initiated the request for every Vercel Preview.
  if (process.env.VERCEL_ENV === "preview") {
    const deploymentUrl = process.env.VERCEL_URL;

    if (!deploymentUrl) {
      throw new Error("Vercel Preview URL is not configured.");
    }

    // VERCEL_URL is a hostname without protocol or path.
    // Only allow Vercel-generated deployment hostnames.
    const previewUrl = new URL(`https://${deploymentUrl}`);

    if (
      previewUrl.protocol !== "https:" ||
      previewUrl.hostname !== deploymentUrl ||
      !previewUrl.hostname.endsWith(".vercel.app") ||
      previewUrl.port ||
      previewUrl.pathname !== "/" ||
      previewUrl.search ||
      previewUrl.hash ||
      previewUrl.username ||
      previewUrl.password
    ) {
      throw new Error("Vercel Preview URL is invalid.");
    }

    return previewUrl.origin;
  }

  // Production and local development use the configured application URL.
  const configuredUrl = process.env.NEXT_PUBLIC_APP_URL;

  if (!configuredUrl) {
    throw new Error("Application URL is not configured.");
  }

  const url = new URL(configuredUrl);

  const isLocalhost =
    url.hostname === "localhost" || url.hostname === "127.0.0.1";

  if (url.protocol !== "https:" && !(isLocalhost && url.protocol === "http:")) {
    throw new Error("Application URL must use HTTPS.");
  }

  if (url.username || url.password) {
    throw new Error("Application URL must not contain credentials.");
  }

  return url.origin;
}

function getSafeEmailChangeError(error: unknown): string {
  const message =
    typeof error === "object" &&
    error !== null &&
    "message" in error &&
    typeof error.message === "string"
      ? error.message
      : "";

  if (message.includes("EMAIL_CHANGE_LIMIT_24H")) {
    return "You have reached the email-change limit for the last 24 hours.";
  }

  if (message.includes("EMAIL_CHANGE_LIMIT_14D")) {
    return "You have reached the email-change limit for the last 14 days.";
  }

  if (message.includes("EMAIL_CHANGE_LIMIT_31D")) {
    return "You have reached the email-change limit for the last 31 days.";
  }

  return "Unable to request an email change. Check your details and try again.";
}

export async function changeEmailAction(
  _previousState: AuthActionState,
  formData: FormData,
): Promise<AuthActionState> {
  const currentPassword = getFormValue(formData, "currentPassword");
  const newEmail = getFormValue(formData, "newEmail").trim().toLowerCase();
  const confirmEmail = getFormValue(formData, "confirmEmail")
    .trim()
    .toLowerCase();

  const emailPattern = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

  if (!currentPassword) {
    return { error: "Enter your current password." };
  }

  if (
    !newEmail ||
    newEmail.length > 254 ||
    !emailPattern.test(newEmail)
  ) {
    return { error: "Enter a valid new email address." };
  }

  if (newEmail !== confirmEmail) {
    return { error: "The email addresses do not match." };
  }

  try {
    const appUrl = getAppUrl();
    const supabase = await createClient();

    const { data: claimsData, error: claimsError } =
      await supabase.auth.getClaims();

    const sessionUserId = claimsData?.claims?.sub;

    if (
      claimsError ||
      typeof sessionUserId !== "string" ||
      !sessionUserId
    ) {
      return {
        error: "Your session is invalid or expired. Sign in again.",
      };
    }

    const { data: userData, error: userError } =
      await supabase.auth.getUser();

    const currentUser = userData.user;

    if (
      userError ||
      !currentUser ||
      currentUser.id !== sessionUserId ||
      !currentUser.email
    ) {
      return {
        error: "Unable to verify your account. Sign in again.",
      };
    }

    if (currentUser.email.toLowerCase() === newEmail) {
      return {
        error:
          "Your new email address must be different from your current one.",
      };
    }

    // Re-authenticate and ensure the authenticated user matches the session.
    const { data: passwordAuthData, error: passwordAuthError } =
      await supabase.auth.signInWithPassword({
        email: currentUser.email,
        password: currentPassword,
      });

    if (
      passwordAuthError ||
      passwordAuthData.user?.id !== sessionUserId
    ) {
      return {
        error: "Unable to verify your current password.",
      };
    }

    const emailRedirectTo =
      `${appUrl}/auth/callback?next=/profile?email=confirmation`;

    const { error: updateError } = await supabase.auth.updateUser(
      { email: newEmail },
      { emailRedirectTo },
    );

    if (updateError) {
      return {
        error: getSafeEmailChangeError(updateError),
      };
    }

    return {
      message:
        "A verification link has been requested for your new email address. " +
        "Follow the instructions in the email to complete the change. " +
        "Your account email will not change until Supabase verifies it.",
    };
  } catch {
    return {
      error:
        "Email change is temporarily unavailable. Please try again.",
    };
  }
}
