import { timingSafeEqual } from "node:crypto";

import { createAdminClient } from "@/lib/supabase/admin";

export const runtime = "nodejs";

const CLAIM_BATCH_SIZE = 5;
const RETRY_SECONDS = 900;

const STORAGE_PAGE_SIZE = 200;
const STORAGE_DELETE_BATCH_SIZE = 1000;
const MAX_OBJECTS_PER_CLAIM = 2000;

type AccountDeletionClaim = {
  user_id: string;
  lease_token: string;
  attempt_count: number;
  delete_after: string;
};

type StorageObjectRow = {
  id: string;
  bucket_id: string | null;
  name: string | null;
  owner_id: string | null;
  version: string | null;
  archived_at: string | null;
  is_versioned: boolean;
  is_delete_marker: boolean;
};

type StorageDeleteEntry =
  | string
  | {
      path: string;
      versionId: string;
    };

type AdminClient = ReturnType<typeof createAdminClient>;

type ReleaseErrorCode =
  | "STORAGE_CLEANUP_FAILED"
  | "AUTH_DELETE_FAILED"
  | "WORKER_UNEXPECTED_ERROR";

class StorageCleanupError extends Error {
  constructor() {
    super("STORAGE_CLEANUP_FAILED");
    this.name = "StorageCleanupError";
  }
}

function isAuthorized(request: Request): boolean {
  const secret = process.env.CRON_SECRET;

  if (!secret || secret.length < 16) {
    return false;
  }

  const supplied = Buffer.from(
    request.headers.get("authorization") ?? "",
    "utf8",
  );
  const expected = Buffer.from(`Bearer ${secret}`, "utf8");

  return (
    supplied.length === expected.length &&
    timingSafeEqual(supplied, expected)
  );
}

async function releaseClaim(
  admin: AdminClient,
  claim: AccountDeletionClaim,
  errorCode: ReleaseErrorCode,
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

async function renewAndValidateLease(
  admin: AdminClient,
  claim: AccountDeletionClaim,
): Promise<boolean> {
  try {
    const { data: renewed, error: renewError } = await admin.rpc(
      "renew_account_deletion_claim",
      {
        p_user_id: claim.user_id,
        p_lease_token: claim.lease_token,
      },
    );

    if (renewError || renewed !== true) {
      return false;
    }

    const { data: valid, error: validationError } = await admin.rpc(
      "validate_account_deletion_claim",
      {
        p_user_id: claim.user_id,
        p_lease_token: claim.lease_token,
      },
    );

    return !validationError && valid === true;
  } catch {
    return false;
  }
}

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function isUuid(value: unknown): value is string {
  return typeof value === "string" && UUID_PATTERN.test(value);
}

function isAccountDeletionClaim(
  value: unknown,
): value is AccountDeletionClaim {
  if (!value || typeof value !== "object") {
    return false;
  }

  const claim = value as Record<string, unknown>;

  return (
    isUuid(claim.user_id) &&
    isUuid(claim.lease_token) &&
    typeof claim.attempt_count === "number" &&
    Number.isSafeInteger(claim.attempt_count) &&
    claim.attempt_count > 0 &&
    typeof claim.delete_after === "string" &&
    Number.isFinite(Date.parse(claim.delete_after))
  );
}

function isStorageObjectRow(value: unknown): value is StorageObjectRow {
  if (!value || typeof value !== "object") {
    return false;
  }

  const row = value as Record<string, unknown>;

  return (
    isUuid(row.id) &&
    (typeof row.bucket_id === "string" || row.bucket_id === null) &&
    (typeof row.name === "string" || row.name === null) &&
    (typeof row.owner_id === "string" || row.owner_id === null) &&
    (typeof row.version === "string" || row.version === null) &&
    (typeof row.archived_at === "string" || row.archived_at === null) &&
    typeof row.is_versioned === "boolean" &&
    typeof row.is_delete_marker === "boolean"
  );
}

function toStorageDeleteEntry(row: StorageObjectRow): StorageDeleteEntry {
  if (
    !row.bucket_id ||
    row.bucket_id.trim().length === 0 ||
    !row.name ||
    row.name.length === 0 ||
    row.name.startsWith("/") ||
    row.name.includes("\0")
  ) {
    throw new StorageCleanupError();
  }

  // A known version must always be deleted by its exact version ID.
  // A plain path deletion in a versioned bucket can create a delete marker
  // instead of permanently deleting the intended version.
  if (row.version !== null) {
    if (row.version.length === 0) {
      throw new StorageCleanupError();
    }

    return {
      path: row.name,
      versionId: row.version,
    };
  }

  // Never use a path-only deletion when metadata indicates that this row
  // may represent an archived version, versioned object, or delete marker.
  if (
    row.is_versioned ||
    row.is_delete_marker ||
    row.archived_at !== null
  ) {
    throw new StorageCleanupError();
  }

  return row.name;
}

async function discoverStorageObjects(
  admin: AdminClient,
  claim: AccountDeletionClaim,
  afterId: string | null,
  limit: number,
): Promise<StorageObjectRow[]> {
  try {
    const { data, error } = await admin.rpc(
      "list_account_storage_objects",
      {
        p_user_id: claim.user_id,
        p_after_id: afterId,
        p_limit: limit,
      },
    );

    if (error || !Array.isArray(data) || data.length > limit) {
      throw new StorageCleanupError();
    }

    if (!data.every(isStorageObjectRow)) {
      throw new StorageCleanupError();
    }

    // The discovery RPC must return only objects owned by this exact
    // account. Null or foreign ownership is an integrity failure.
    if (!data.every((row) => row.owner_id === claim.user_id)) {
      throw new StorageCleanupError();
    }

    // Enforce strictly increasing cursor order. This prevents a malformed
    // RPC response from causing skipped rows or an infinite pagination loop.
    let previousId = afterId;

    for (const row of data) {
      if (previousId !== null && row.id <= previousId) {
        throw new StorageCleanupError();
      }

      previousId = row.id;
    }

    return data;
  } catch {
    throw new StorageCleanupError();
  }
}

async function removeStorageBatch(
  admin: AdminClient,
  claim: AccountDeletionClaim,
  bucketId: string,
  entries: StorageDeleteEntry[],
): Promise<void> {
  if (
    entries.length === 0 ||
    entries.length > STORAGE_DELETE_BATCH_SIZE
  ) {
    throw new StorageCleanupError();
  }

  // Every destructive Storage API call requires a fresh valid lease.
  if (!(await renewAndValidateLease(admin, claim))) {
    throw new StorageCleanupError();
  }

  try {
    const { error } = await admin.storage
      .from(bucketId)
      .remove(entries);

    if (error) {
      throw new StorageCleanupError();
    }
  } catch {
    throw new StorageCleanupError();
  }
}

async function cleanupStorage(
  admin: AdminClient,
  claim: AccountDeletionClaim,
): Promise<void> {
  let afterId: string | null = null;
  let processed = 0;

  while (true) {
    const rows = await discoverStorageObjects(
      admin,
      claim,
      afterId,
      STORAGE_PAGE_SIZE,
    );

    if (rows.length === 0) {
      break;
    }

    const byBucket = new Map<string, StorageDeleteEntry[]>();

    for (const row of rows) {
      // Defense in depth: unexpected ownership must stop deletion.
      if (row.owner_id !== claim.user_id) {
        throw new StorageCleanupError();
      }

      const entry = toStorageDeleteEntry(row);
      const entries = byBucket.get(row.bucket_id!) ?? [];

      entries.push(entry);
      byBucket.set(row.bucket_id!, entries);

      processed += 1;

      if (processed > MAX_OBJECTS_PER_CLAIM) {
        throw new StorageCleanupError();
      }
    }

    for (const [bucketId, entries] of byBucket) {
      for (
        let offset = 0;
        offset < entries.length;
        offset += STORAGE_DELETE_BATCH_SIZE
      ) {
        const batch = entries.slice(
          offset,
          offset + STORAGE_DELETE_BATCH_SIZE,
        );

        await removeStorageBatch(admin, claim, bucketId, batch);
      }
    }

    // Advance using the last discovered UUID, not an offset. Deleting
    // earlier rows therefore cannot shift later rows out of the scan.
    afterId = rows[rows.length - 1].id;

    if (processed >= MAX_OBJECTS_PER_CLAIM) {
      // Exactly MAX_OBJECTS_PER_CLAIM is allowed. Probe one row beyond the
      // cursor and retry only if more owned objects remain.
      const additionalRows = await discoverStorageObjects(
        admin,
        claim,
        afterId,
        1,
      );

      if (additionalRows.length > 0) {
        throw new StorageCleanupError();
      }

      break;
    }

    if (rows.length < STORAGE_PAGE_SIZE) {
      break;
    }
  }

  // Start a new scan from the beginning. This detects objects that appeared
  // during cleanup and prevents Auth deletion while owned rows remain.
  const remaining = await discoverStorageObjects(
    admin,
    claim,
    null,
    1,
  );

  if (remaining.length > 0) {
    throw new StorageCleanupError();
  }
}

async function processClaim(
  admin: AdminClient,
  claim: AccountDeletionClaim,
): Promise<"deleted" | "retried" | "skipped"> {
  if (!(await renewAndValidateLease(admin, claim))) {
    return "skipped";
  }

  try {
    await cleanupStorage(admin, claim);
  } catch {
    const released = await releaseClaim(
      admin,
      claim,
      "STORAGE_CLEANUP_FAILED",
    );

    if (released) {
      return "retried";
    }

    console.error(
      "[account-deletion-worker] Storage cleanup failed and claim release failed.",
    );

    return "skipped";
  }

  // Revalidate immediately before the irreversible Auth deletion.
  if (!(await renewAndValidateLease(admin, claim))) {
    return "skipped";
  }

  try {
    const { error } = await admin.auth.admin.deleteUser(claim.user_id);

    if (error) {
      const released = await releaseClaim(
        admin,
        claim,
        "AUTH_DELETE_FAILED",
      );

      return released ? "retried" : "skipped";
    }

    // The Auth deletion trigger writes the audit event in the same
    // database transaction. The queue row is removed by its FK cascade.
    return "deleted";
  } catch {
    const released = await releaseClaim(
      admin,
      claim,
      "WORKER_UNEXPECTED_ERROR",
    );

    return released ? "retried" : "skipped";
  }
}

export async function GET(request: Request): Promise<Response> {
  if (!isAuthorized(request)) {
    return Response.json({ error: "Unauthorized" }, { status: 401 });
  }

  let admin: AdminClient;

  try {
    admin = createAdminClient();
  } catch {
    console.error(
      "[account-deletion-worker] Admin configuration unavailable.",
    );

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

    if (error || !Array.isArray(data)) {
      console.error("[account-deletion-worker] Claim operation failed.");

      return Response.json(
        { error: "Unable to claim deletion requests." },
        { status: 503 },
      );
    }

    if (
      data.length > CLAIM_BATCH_SIZE ||
      !data.every(isAccountDeletionClaim)
    ) {
      console.error(
        "[account-deletion-worker] Claim response failed validation.",
      );

      return Response.json(
        { error: "Unable to claim deletion requests." },
        { status: 503 },
      );
    }

    claims = data;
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
    const result = await processClaim(admin, claim);

    if (result === "deleted") {
      deleted += 1;
    } else if (result === "retried") {
      retried += 1;
    } else {
      skipped += 1;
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
