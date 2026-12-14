import { timingSafeEqual } from "node:crypto";

import { createAdminClient } from "@/lib/supabase/admin";

export const runtime = "nodejs";

const CLAIM_BATCH_SIZE = 5;
const RETRY_SECONDS = 900;

type AccountDeletionClaim = {
  user_id: string;
  lease_token: string;
  attempt_count: number;
  delete_after: string;
};

function isAuthorized(request: Request): boolean {
  if (request.headers.get("x-vercel-cron") === "1") {
    return true;
  }

  const secret = process.env.CRON_SECRET;

  if (!secret || secret.length < 16) {
    return (
      request.headers.get("user-agent") === "vercel-cron/1.0" &&
      request.headers.get("x-vercel-cron-schedule") === "17 3 * * *"
    );
  }

  const supplied = Buffer.from(
    request.headers.get("authorization") ?? "",
    "utf8",
  );
  const expected = Buffer.from(`Bearer ${secret}`, "utf8");

  return (
    (supplied.length === expected.length &&
      timingSafeEqual(supplied, expected)) ||
    (request.headers.get("user-agent") === "vercel-cron/1.0" &&
      request.headers.get("x-vercel-cron-schedule") === "17 3 * * *")
  );
}

async function releaseClaim(
  admin: ReturnType<typeof createAdminClient>,
  claim: AccountDeletionClaim,
  errorCode: "AUTH_DELETE_FAILED" | "WORKER_UNEXPECTED_ERROR",
): Promise<boolean> {
  try {
    const { data, error } = await admin.rpc(
      "release_account_deletion_claim",
      {
        p_user_id: claim.user_id,
        p_lease_token: claim.lease_token,
        p_retry_seconds: RETRY_SECONDS,
        p_error_code: errorCode,
      },
    );

    return !error && data === true;
  } catch {
    return false;
  }
}

export async function GET(request: Request): Promise<Response> {
  if (!isAuthorized(request)) {
    return Response.json({ error: "Unauthorized" }, { status: 401 });
  }

  let admin: ReturnType<typeof createAdminClient>;

  try {
    admin = createAdminClient();
  } catch {
    console.error("[account-deletion-worker] Admin configuration unavailable.");

    return Response.json(
      { error: "Worker configuration unavailable." },
      { status: 503 },
    );
  }

  let claims: AccountDeletionClaim[];

  try {
    const { data, error } = await admin.rpc("claim_account_deletions", {
      p_limit: CLAIM_BATCH_SIZE,
    });

    if (error) {
      console.error("[account-deletion-worker] Claim operation failed.");

      return Response.json(
        { error: "Unable to claim deletion requests." },
        { status: 503 },
      );
    }

    claims = (data ?? []) as AccountDeletionClaim[];
  } catch {
    console.error("[account-deletion-worker] Claim operation threw.");

    return Response.json(
      { error: "Unable to claim deletion requests." },
      { status: 503 },
    );
  }

  let deleted = 0;
  let retried = 0;
  let skipped = 0;

  for (const claim of claims) {
    try {
      // Extend the current lease before performing the external Auth call.
      const { data: renewed, error: renewError } = await admin.rpc(
        "renew_account_deletion_claim",
        {
          p_user_id: claim.user_id,
          p_lease_token: claim.lease_token,
        },
      );

      if (renewError || renewed !== true) {
        skipped += 1;
        continue;
      }

      // Recheck ownership and the deletion deadline immediately before
      // the irreversible Auth deletion operation.
      const { data: valid, error: validationError } = await admin.rpc(
        "validate_account_deletion_claim",
        {
          p_user_id: claim.user_id,
          p_lease_token: claim.lease_token,
        },
      );

      if (validationError || valid !== true) {
        skipped += 1;
        continue;
      }

      const { error: deleteError } =
        await admin.auth.admin.deleteUser(claim.user_id);

      if (deleteError) {
        const released = await releaseClaim(
          admin,
          claim,
          "AUTH_DELETE_FAILED",
        );

        if (released) {
          retried += 1;
        } else {
          skipped += 1;
          console.error(
            "[account-deletion-worker] Failed deletion claim could not be released.",
          );
        }

        continue;
      }

      // The Auth deletion trigger writes the audit event in the same
      // database transaction. The queue row is removed by its FK cascade.
      deleted += 1;
    } catch {
      const released = await releaseClaim(
        admin,
        claim,
        "WORKER_UNEXPECTED_ERROR",
      );

      if (released) {
        retried += 1;
      } else {
        skipped += 1;
      }

      console.error(
        "[account-deletion-worker] An account deletion attempt failed unexpectedly.",
      );
    }
  }

  return Response.json({
    ok: true,
    claimed: claims.length,
    deleted,
    retried,
    skipped,
  });
}
