"use client";

import Link from "next/link";
import { useActionState } from "react";

import { changeEmailAction } from "@/app/auth/change-email-actions";
import type { AuthActionState } from "@/app/auth/actions";

import styles from "@/components/auth/auth-form.module.css";

const initialState: AuthActionState = {};

export function ChangeEmailForm() {
  const [state, formAction, pending] = useActionState(
    changeEmailAction,
    initialState,
  );

  return (
    <section className={styles.formCard}>
      <h1 className={styles.title}>Change email address</h1>

      <p className={styles.description}>
        Enter your current password and the new email address. You must
        verify the new address before the change is completed.
      </p>

      <p className={styles.description} role="note">
        <strong>Important: Confirm both email addresses.</strong>{" "}
        To complete your email change, open the confirmation email sent
        to your current email address and the confirmation email sent to
        your new email address. Your profile email will not update until
        both confirmations are completed.
      </p>

      <form action={formAction} className={styles.form}>
        <div className={styles.field}>
          <label className={styles.label} htmlFor="currentPassword">
            Current password
          </label>
          <input
            className={styles.input}
            id="currentPassword"
            name="currentPassword"
            type="password"
            autoComplete="current-password"
            required
          />
        </div>

        <div className={styles.field}>
          <label className={styles.label} htmlFor="newEmail">
            New email address
          </label>
          <input
            className={styles.input}
            id="newEmail"
            name="newEmail"
            type="email"
            autoComplete="email"
            maxLength={254}
            required
          />
        </div>

        <div className={styles.field}>
          <label className={styles.label} htmlFor="confirmEmail">
            Confirm new email address
          </label>
          <input
            className={styles.input}
            id="confirmEmail"
            name="confirmEmail"
            type="email"
            autoComplete="email"
            maxLength={254}
            required
          />
        </div>

        {state.error ? (
          <p className={styles.error} role="alert">
            {state.error}
          </p>
        ) : null}

        {state.message ? (
          <p className={styles.message} role="status">
            {state.message}
          </p>
        ) : null}

        <button
          className={styles.submit}
          type="submit"
          disabled={pending}
        >
          {pending ? "Requesting change..." : "Request email change"}
        </button>
      </form>

      <p className={styles.helper}>
        <Link className={styles.link} href="/profile">
          Back to profile
        </Link>
      </p>
    </section>
  );
}
