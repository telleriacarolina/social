"use server";

import { redirect } from "next/navigation";

import { createAdminClient } from "@/lib/supabase/admin";
import { createPasswordVerificationClient } from "@/lib/supabase/reauth";
import { createClient } from "@/lib/supabase/server";

export type DeleteAccountActionState = {
  error?: string;
};

const GENERIC_ERROR =
  "We could not complete your account deletion request. Please check your details and try again.";

function getFormValue(formData: FormData, name: string): string {
  const value = formData.get(name);

  return typeof value === "string" ? value.trim() : "";
}

export async function requestAccountDeletionAction(
  _previousState: DeleteAccountActionState,
  formData: FormData,
): Promise<DeleteAccountActionState> {
  const password = getFormValue(formData, "password");
  const confirmation = getFormValue(formData, "confirmDeletion");

  if (!password) {
    return { error: "Enter your current password to continue." };
  }

  if (confirmation !== "yes") {
    return {
      error: "Confirm that you understand your account will be scheduled for deletion.",
    };
  }

  const supabase = await createClient();

  const {
    data: { user },
    error: userError,
  } = await supabase.auth.getUser();

  if (userError || !user || !user.email) {
    return {
      error: "Your session could not be verified. Sign in again and retry.",
    };
  }

  // Verify the current password without replacing the user's cookie session.
  const verificationClient = createPasswordVerificationClient();

  const {
    data: verification,
    error: verificationError,
  } = await verificationClient.auth.signInWithPassword({
    email: user.email,
    password,
  });

  if (
    verificationError ||
    !verification.user ||
    !verification.session ||
    verification.user.id !== user.id
  ) {
    return { error: "Your current password is incorrect." };
  }

  // The user ID comes from the verified server-side session, never the form.
  const admin = createAdminClient();

  const { error: requestError } = await admin.rpc(
    "request_account_deletion",
    {
      p_user_id: user.id,
    },
  );

  if (requestError) {
    // Do not log credentials, tokens, or raw authentication responses.
    console.error("Account deletion request failed.");

    return { error: GENERIC_ERROR };
  }

  // The account is now locked by the pending-deletion database state.
  // Attempt global session revocation using the verified user's JWT.
  const { error: revokeError } = await admin.auth.admin.signOut(
    verification.session.access_token,
    "global",
  );

  if (revokeError) {
    // The database lock remains in place. The proxy and RLS checks must
    // continue blocking access even if session revocation encounters an error.
    console.error("Global session revocation failed after account deletion request.");
  }

  // Clear the current browser session as well.
  const { error: localSignOutError } = await supabase.auth.signOut();

  if (localSignOutError) {
    console.error("Local session sign-out failed after account deletion request.");
  }

  redirect("/account/deletion-pending");
}
