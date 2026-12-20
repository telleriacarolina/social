import Link from "next/link";
import { redirect } from "next/navigation";

import { requestAccountDeletionAction } from "@/app/account/actions";
import { createClient } from "@/lib/supabase/server";

type AccountPageProps = {
  searchParams?: Promise<{
    error?: string;
  }>;
};

function getErrorMessage(error: string | undefined): string | null {
  switch (error) {
    case "missing-password":
      return "Enter your current password to continue.";

    case "confirmation-required":
      return "Confirm that you understand the account-deletion request before continuing.";

    case "invalid-password":
      return "Your current password could not be verified. Check it and try again.";

    case "request-failed":
    case "unavailable":
      return "We could not schedule account deletion. Please try again later.";

    default:
      return null;
  }
}

export default async function AccountPage({
  searchParams,
}: AccountPageProps) {
  const params: { error?: string } = searchParams
    ? await searchParams
    : {};

  const supabase = await createClient();

  const {
    data: { user },
    error,
  } = await supabase.auth.getUser();

  if (error || !user) {
    redirect("/login?next=/account");
  }

  const errorMessage = getErrorMessage(params.error);

  return (
    <main className="page-shell">
      <section className="content-card">
        <h1 className="page-title">Account settings</h1>

        <p className="page-description">{user.email}</p>

        <h2>Delete your account</h2>

        <p>
          You can request permanent deletion of your Social account. Your
          account will enter a 30-day grace period beginning when the request
          is accepted. During that period, account access is restricted.
        </p>

        <p>
          To cancel the request, sign in again with your current email address
          and password before the deletion process starts and before the
          deadline. Once processing has started, cancellation is no longer
          available.
        </p>

        {errorMessage ? (
          <p className="notice notice--error" role="alert">
            {errorMessage}
          </p>
        ) : null}

        <form action={requestAccountDeletionAction} className="form-stack">
          <div className="form-field">
            <label className="form-label" htmlFor="currentPassword">
              Current password
            </label>

            <input
              className="form-control"
              id="currentPassword"
              name="currentPassword"
              type="password"
              autoComplete="current-password"
              required
            />
          </div>

          <div className="form-field">
            <label className="form-label">
              <input
                name="confirmDeletion"
                type="checkbox"
                required
              />{" "}
              I understand that my account will be scheduled for permanent
              deletion after the 30-day grace period.
            </label>
          </div>

          <div className="page-actions">
            <button className="button button--primary" type="submit">
              Request account deletion
            </button>

            <Link href="/profile" className="button button--secondary">
              Back to profile
            </Link>
          </div>
        </form>
      </section>
    </main>
  );
}
