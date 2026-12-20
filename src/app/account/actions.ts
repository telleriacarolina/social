"use server";

import { redirect } from "next/navigation";

import { createAdminClient } from "@/lib/supabase/admin";
import { createClient } from "@/lib/supabase/server";

function getFormValue(formData: FormData, name: string): string {
  const value = formData.get(name);
  return typeof value === "string" ? value : "";
}

/**
 * Schedule account deletion only after verifying the current password.
 *
 * The user ID always comes from Supabase's authenticated identity.
 * No user ID supplied by the browser is trusted.
 */
export async function requestAccountDeletionAction(
  formData: FormData,
): Promise<void> {
  const currentPassword = getFormValue(formData, "currentPassword");
  const confirmation = getFormValue(formData, "confirmDeletion");

  if (!currentPassword) {
    redirect("/account?error=missing-password");
  }

  if (confirmation !== "on") {
    redirect("/account?error=confirmation-required");
  }

  let supabase: Awaited<ReturnType<typeof createClient>>;

  try {
    supabase = await createClient();
  } catch {
    redirect("/account?error=unavailable");
  }

  let authenticatedUser: { id: string; email?: string } | null = null;

  try {
    const { data, error } = await supabase.auth.getUser();

    if (!error) {
      authenticatedUser = data.user;
    }
  } catch {
    // Authentication lookup failures must not permit deletion.
  }

  if (!authenticatedUser?.id || !authenticatedUser.email) {
    redirect("/login?next=/account");
  }

  let verifiedUserId: string | undefined;

  try {
    const { data, error } = await supabase.auth.signInWithPassword({
      email: authenticatedUser.email,
      password: currentPassword,
    });

    if (
      !error &&
      data.user?.id === authenticatedUser.id &&
      data.session?.user?.id === authenticatedUser.id
    ) {
      verifiedUserId = data.user.id;
    }
  } catch {
    // Do not expose authentication provider details.
  }

  if (verifiedUserId !== authenticatedUser.id) {
    redirect("/account?error=invalid-password");
  }

  let requestScheduled = false;

  try {
    const admin = createAdminClient();

    const { data, error } = await admin.rpc("request_account_deletion", {
      p_user_id: verifiedUserId,
    });

    requestScheduled =
      !error &&
      typeof data === "string" &&
      Number.isFinite(Date.parse(data));
  } catch {
    // Keep privileged client and database errors private.
  }

  if (!requestScheduled) {
    redirect("/account?error=request-failed");
  }

  redirect("/account/deletion-pending");
}
