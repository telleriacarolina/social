import Link from "next/link";

export default function AccountDeletionPendingPage() {
  return (
    <main className="page-shell">
      <section className="content-card">
        <h1 className="page-title">Account deletion scheduled</h1>

        <p className="page-description">
          Your account has been scheduled for deletion. Your account access
          is restricted while the request is pending.
        </p>

        <p>
          Your account is scheduled to be permanently deleted after a
          30-day grace period beginning when you submitted the request.
        </p>

        <h2>Changed your mind?</h2>

        <p>
          You can cancel the request before the deletion deadline by signing
          in with your current email address and password. A successful
          password sign-in cancels the pending deletion.
        </p>

        <p>
          Once the deletion process has started, the request can no longer
          be cancelled.
        </p>

        <div className="page-actions">
          <Link href="/login" className="button button--primary">
            Sign in to cancel deletion
          </Link>
          <Link href="/" className="button button--secondary">
            Return home
          </Link>
        </div>
      </section>
    </main>
  );
}
