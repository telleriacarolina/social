import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { createAdminClientMock } = vi.hoisted(() => ({
  createAdminClientMock: vi.fn(),
}));

vi.mock("@/lib/supabase/admin", () => ({
  createAdminClient: createAdminClientMock,
}));

import { GET } from "@/app/api/cron/account-deletions/route";

const TEST_SECRET = "test-cron-secret-with-sufficient-length";

type Claim = {
  user_id: string;
  lease_token: string;
  attempt_count: number;
  delete_after: string;
};

type StorageRow = {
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

const claim: Claim = {
  user_id: "00000000-0000-4000-8000-000000000010",
  lease_token: "00000000-0000-4000-8000-000000000011",
  attempt_count: 1,
  delete_after: "2026-01-01T00:00:00.000Z",
};

const ownedObject: StorageRow = {
  id: "00000000-0000-0000-0000-000000000001",
  bucket_id: "future-bucket",
  name: "arbitrary/path/image.png",
  owner_id: claim.user_id,
  version: null,
  archived_at: null,
  is_versioned: false,
  is_delete_marker: false,
};

function makeObject(
  index: number,
  overrides: Partial<StorageRow> = {},
): StorageRow {
  return {
    ...ownedObject,
    id: `00000000-0000-0000-0000-${index
      .toString(16)
      .padStart(12, "0")}`,
    name: `arbitrary/path/object-${index}.png`,
    ...overrides,
  };
}

function authorizedRequest() {
  return new Request("https://social.example.com/api/cron/account-deletions", {
    method: "GET",
    headers: {
      authorization: `Bearer ${TEST_SECRET}`,
    },
  });
}

function createAdminMock(options: {
  claims?: Claim[];
  claimError?: Error | null;
  renewResult?: boolean;
  renewResults?: boolean[];
  renewError?: Error | null;
  validateResult?: boolean;
  validateResults?: boolean[];
  validateError?: Error | null;
  deleteError?: Error | null;
  deleteThrows?: Error;
  releaseResult?: boolean;
  releaseError?: Error | null;
  storageRows?: StorageRow[];
  discoveryError?: Error | null;
  discoveryErrorAfterCalls?: number;
  invalidDiscoveryData?: unknown;
  storageRemoveError?: Error | null;
  storageRemoveThrows?: Error;
  injectAfterRemove?: StorageRow;
  storageRemoveNoop?: boolean;
} = {}) {
  const {
    claims = [],
    claimError = null,
    renewResult = true,
    renewResults,
    renewError = null,
    validateResult = true,
    validateResults,
    validateError = null,
    deleteError = null,
    deleteThrows,
    releaseResult = true,
    releaseError = null,
    storageRows = [],
    discoveryError = null,
    discoveryErrorAfterCalls,
    invalidDiscoveryData,
    storageRemoveError = null,
    storageRemoveThrows,
    injectAfterRemove,
    storageRemoveNoop = false,
  } = options;

  const inventory = storageRows.map((row) => ({ ...row }));
  let renewCalls = 0;
  let validateCalls = 0;
  let discoveryCalls = 0;
  let injected = false;

  const rpc = vi.fn(async (name: string, args?: Record<string, unknown>) => {
    switch (name) {
      case "claim_account_deletions":
        return { data: claims, error: claimError };

      case "renew_account_deletion_claim": {
        const result =
          renewResults?.[renewCalls] ?? renewResult;

        renewCalls += 1;

        return {
          data: result,
          error: renewError,
        };
      }

      case "validate_account_deletion_claim": {
        const result =
          validateResults?.[validateCalls] ?? validateResult;

        validateCalls += 1;

        return {
          data: result,
          error: validateError,
        };
      }

      case "release_account_deletion_claim":
        return {
          data: releaseResult,
          error: releaseError,
        };

      case "list_account_storage_objects": {
        discoveryCalls += 1;

        expect(args).toMatchObject({
          p_user_id: claim.user_id,
          p_limit: expect.any(Number),
        });

        if (
          discoveryError &&
          (discoveryErrorAfterCalls === undefined ||
            discoveryCalls >= discoveryErrorAfterCalls)
        ) {
          return {
            data: null,
            error: discoveryError,
          };
        }

        if (invalidDiscoveryData !== undefined) {
          return {
            data: invalidDiscoveryData,
            error: null,
          };
        }

        const afterId = args?.p_after_id;
        const limit = Number(args?.p_limit);

        const data = inventory
          .filter((row) => row.owner_id === claim.user_id)
          .filter(
            (row) =>
              afterId === null ||
              afterId === undefined ||
              row.id > String(afterId),
          )
          .sort((left, right) => left.id.localeCompare(right.id))
          .slice(0, limit);

        return {
          data,
          error: null,
        };
      }

      default:
        throw new Error(`Unexpected RPC: ${name}`);
    }
  });

  const deleteUser = vi.fn(async () => {
    if (deleteThrows) {
      throw deleteThrows;
    }

    return {
      data: { user: null },
      error: deleteError,
    };
  });

  const remove = vi.fn(
    async (bucketId: string, entries: StorageDeleteEntry[]) => {
      if (storageRemoveThrows) {
        throw storageRemoveThrows;
      }

      if (storageRemoveError) {
        return {
          data: null,
          error: storageRemoveError,
        };
      }

      if (!storageRemoveNoop) {
        for (const entry of entries) {
          const path =
            typeof entry === "string" ? entry : entry.path;

          const versionId =
            typeof entry === "string" ? null : entry.versionId;

          const index = inventory.findIndex(
            (row) =>
              row.bucket_id === bucketId &&
              row.name === path &&
              (versionId === null
                ? row.version === null
                : row.version === versionId),
          );

          if (index !== -1) {
            inventory.splice(index, 1);
          }
        }
      }

      if (injectAfterRemove && !injected) {
        inventory.push({ ...injectAfterRemove });
        injected = true;
      }

      return {
        data: [],
        error: null,
      };
    },
  );

  const storage = {
    from: vi.fn((bucketId: string) => ({
      remove: (entries: StorageDeleteEntry[]) =>
        remove(bucketId, entries),
    })),
  };

  const admin = {
    rpc,
    storage,
    auth: {
      admin: {
        deleteUser,
      },
    },
  };

  createAdminClientMock.mockReturnValue(admin);

  return {
    admin,
    rpc,
    deleteUser,
    storage,
    remove,
    inventory,
  };
}

describe("account deletion cron worker", () => {
  const originalSecret = process.env.CRON_SECRET;

  beforeEach(() => {
    vi.clearAllMocks();
    process.env.CRON_SECRET = TEST_SECRET;
  });

  afterEach(() => {
    if (originalSecret === undefined) {
      delete process.env.CRON_SECRET;
    } else {
      process.env.CRON_SECRET = originalSecret;
    }
  });

  it("rejects requests without authorization", async () => {
    const response = await GET(
      new Request("https://social.example.com/api/cron/account-deletions"),
    );

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects a spoofed x-vercel-cron header", async () => {
    const response = await GET(
      new Request("https://social.example.com/api/cron/account-deletions", {
        headers: { "x-vercel-cron": "1" },
      }),
    );

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects spoofed Vercel cron user-agent and schedule headers", async () => {
    const response = await GET(
      new Request("https://social.example.com/api/cron/account-deletions", {
        headers: {
          "user-agent": "vercel-cron/1.0",
          "x-vercel-cron-schedule": "17 3 * * *",
        },
      }),
    );

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects spoofed Vercel headers even when all are supplied", async () => {
    const response = await GET(
      new Request("https://social.example.com/api/cron/account-deletions", {
        headers: {
          "x-vercel-cron": "1",
          "user-agent": "vercel-cron/1.0",
          "x-vercel-cron-schedule": "17 3 * * *",
        },
      }),
    );

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects an incorrect bearer secret", async () => {
    const response = await GET(
      new Request("https://social.example.com/api/cron/account-deletions", {
        headers: { authorization: "Bearer incorrect-secret" },
      }),
    );

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects requests when CRON_SECRET is missing", async () => {
    delete process.env.CRON_SECRET;

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("rejects requests when CRON_SECRET is too short", async () => {
    process.env.CRON_SECRET = "short";

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(401);
    expect(createAdminClientMock).not.toHaveBeenCalled();
  });

  it("returns 503 if admin client configuration is unavailable", async () => {
    createAdminClientMock.mockImplementation(() => {
      throw new Error("Private configuration details");
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(503);
    await expect(response.json()).resolves.toEqual({
      error: "Worker configuration unavailable.",
    });
  });

  it("returns 503 when claiming deletion requests fails", async () => {
    createAdminMock({
      claimError: new Error("Private database error"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(503);
    await expect(response.json()).resolves.toEqual({
      error: "Unable to claim deletion requests.",
    });
  });

  it("returns zero counts when there are no deletion claims", async () => {
    const { rpc, deleteUser } = createAdminMock();

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({
      ok: true,
      claimed: 0,
      deleted: 0,
      retried: 0,
      skipped: 0,
    });

    expect(rpc).toHaveBeenCalledWith("claim_account_deletions", {
      p_limit: 5,
    });
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("does not delete an account when lease renewal fails", async () => {
    const { deleteUser } = createAdminMock({
      claims: [claim],
      renewResult: false,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      claimed: 1,
      deleted: 0,
      retried: 0,
      skipped: 1,
    });

    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("does not delete an account when lease renewal returns an error", async () => {
    const { deleteUser } = createAdminMock({
      claims: [claim],
      renewError: new Error("Private renewal error"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      skipped: 1,
    });

    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("does not delete an account when lease validation fails", async () => {
    const { deleteUser } = createAdminMock({
      claims: [claim],
      validateResult: false,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      skipped: 1,
    });

    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("does not delete an account when lease validation returns an error", async () => {
    const { deleteUser } = createAdminMock({
      claims: [claim],
      validateError: new Error("Private validation error"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      skipped: 1,
    });

    expect(deleteUser).not.toHaveBeenCalled();
  });

  it.each([
    {
      label: "invalid user UUID",
      invalidClaim: {
        ...claim,
        user_id: "not-a-uuid",
      },
    },
    {
      label: "invalid lease UUID",
      invalidClaim: {
        ...claim,
        lease_token: "not-a-uuid",
      },
    },
    {
      label: "zero attempt count",
      invalidClaim: {
        ...claim,
        attempt_count: 0,
      },
    },
    {
      label: "invalid deletion deadline",
      invalidClaim: {
        ...claim,
        delete_after: "not-a-date",
      },
    },
  ])("rejects a claim with $label", async ({ invalidClaim }) => {
    const { deleteUser, rpc } = createAdminMock({
      claims: [invalidClaim],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(503);
    expect(deleteUser).not.toHaveBeenCalled();

    expect(
      rpc.mock.calls.filter(
        ([name]) => name !== "claim_account_deletions",
      ),
    ).toHaveLength(0);
  });

  it("rejects a claim batch larger than the configured limit", async () => {
    const { deleteUser, rpc } = createAdminMock({
      claims: Array.from({ length: 6 }, () => ({ ...claim })),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(503);
    expect(deleteUser).not.toHaveBeenCalled();

    expect(
      rpc.mock.calls.filter(
        ([name]) => name !== "claim_account_deletions",
      ),
    ).toHaveLength(0);
  });

  it("deletes an account when no owned Storage objects exist", async () => {
    const { rpc, deleteUser, remove } = createAdminMock({
      claims: [claim],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      claimed: 1,
      deleted: 1,
      retried: 0,
      skipped: 0,
    });

    expect(rpc).toHaveBeenCalledWith(
      "list_account_storage_objects",
      expect.objectContaining({
        p_user_id: claim.user_id,
        p_after_id: null,
        p_limit: 200,
      }),
    );

    expect(remove).not.toHaveBeenCalled();
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
  });

  it("deletes an owned non-versioned object through Storage API first", async () => {
    const { deleteUser, storage, remove } = createAdminMock({
      claims: [claim],
      storageRows: [ownedObject],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 1,
      retried: 0,
      skipped: 0,
    });

    expect(storage.from).toHaveBeenCalledWith("future-bucket");
    expect(remove).toHaveBeenCalledWith(
      "future-bucket",
      ["arbitrary/path/image.png"],
    );
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);

    expect(remove.mock.invocationCallOrder[0]).toBeLessThan(
      deleteUser.mock.invocationCallOrder[0],
    );
  });

  it("deletes an exact version instead of creating a delete marker", async () => {
    const versionedObject: StorageRow = {
      ...ownedObject,
      version: "version-id-123",
      archived_at: "2026-01-01T00:00:00.000Z",
      is_versioned: true,
    };

    const { remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: [versionedObject],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(remove).toHaveBeenCalledWith("future-bucket", [
      {
        path: versionedObject.name!,
        versionId: "version-id-123",
      },
    ]);
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
  });

  it("deletes an exact delete-marker version", async () => {
    const marker: StorageRow = {
      ...ownedObject,
      version: "delete-marker-version",
      is_versioned: true,
      is_delete_marker: true,
    };

    const { remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: [marker],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(remove).toHaveBeenCalledWith("future-bucket", [
      {
        path: marker.name!,
        versionId: "delete-marker-version",
      },
    ]);
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
  });

  it("preserves rows owned by another user or with null ownership", async () => {
    const otherOwner: StorageRow = {
      ...ownedObject,
      owner_id: "another-user-id",
    };

    const nullOwner: StorageRow = {
      ...ownedObject,
      id: "00000000-0000-0000-0000-000000000002",
      owner_id: null,
    };

    const { remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: [otherOwner, nullOwner],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(remove).not.toHaveBeenCalled();
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
  });

  it.each([
    {
      label: "missing bucket metadata",
      overrides: { bucket_id: null },
    },
    {
      label: "missing object path",
      overrides: { name: null },
    },
    {
      label: "empty object path",
      overrides: { name: "" },
    },
    {
      label: "absolute object path",
      overrides: { name: "/unsafe/path" },
    },
    {
      label: "empty bucket name",
      overrides: { bucket_id: " " },
    },
  ])("fails closed for $label", async ({ overrides }) => {
    const malformed: StorageRow = {
      ...ownedObject,
      ...overrides,
    };

    const { remove, deleteUser, rpc } = createAdminMock({
      claims: [claim],
      storageRows: [malformed],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).not.toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();

    expect(rpc).toHaveBeenCalledWith(
      "release_account_deletion_claim",
      expect.objectContaining({
        p_error_code: "STORAGE_CLEANUP_FAILED",
      }),
    );
  });

  it.each([
    {
      label: "versioned object",
      overrides: {
        is_versioned: true,
        version: null,
      },
    },
    {
      label: "archived object",
      overrides: {
        archived_at: "2026-01-01T00:00:00.000Z",
        version: null,
      },
    },
    {
      label: "delete marker",
      overrides: {
        is_delete_marker: true,
        version: null,
      },
    },
  ])("fails closed for a $label without a version ID", async ({
    overrides,
  }) => {
    const malformed: StorageRow = {
      ...ownedObject,
      ...overrides,
    };

    const { remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: [malformed],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).not.toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("retries when Storage discovery fails", async () => {
    const { rpc, deleteUser } = createAdminMock({
      claims: [claim],
      discoveryError: new Error("Private database error"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
      skipped: 0,
    });

    expect(deleteUser).not.toHaveBeenCalled();

    expect(rpc).toHaveBeenCalledWith(
      "release_account_deletion_claim",
      expect.objectContaining({
        p_error_code: "STORAGE_CLEANUP_FAILED",
      }),
    );
  });

  it("fails closed when discovery returns malformed data", async () => {
    const { deleteUser, remove } = createAdminMock({
      claims: [claim],
      invalidDiscoveryData: [{ unexpected: "row" }],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).not.toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it.each([
    {
      label: "a foreign-owned object",
      owner_id: "00000000-0000-4000-8000-000000000099",
    },
    {
      label: "an object with null ownership",
      owner_id: null,
    },
  ])(
    "fails closed when discovery returns $label",
    async ({ owner_id }) => {
      const unexpectedRow: StorageRow = {
        ...ownedObject,
        owner_id,
      };

      const { deleteUser, remove, rpc } = createAdminMock({
        claims: [claim],
        invalidDiscoveryData: [unexpectedRow],
      });

      const response = await GET(authorizedRequest());

      expect(response.status).toBe(200);
      await expect(response.json()).resolves.toMatchObject({
        deleted: 0,
        retried: 1,
        skipped: 0,
      });

      expect(remove).not.toHaveBeenCalled();
      expect(deleteUser).not.toHaveBeenCalled();

      expect(rpc).toHaveBeenCalledWith(
        "release_account_deletion_claim",
        expect.objectContaining({
          p_error_code: "STORAGE_CLEANUP_FAILED",
        }),
      );
    },
  );

  it("retries when Storage API deletion returns an error", async () => {
    const { deleteUser, remove } = createAdminMock({
      claims: [claim],
      storageRows: [ownedObject],
      storageRemoveError: new Error("Private Storage provider error"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("retries when Storage API deletion throws", async () => {
    const { deleteUser, remove } = createAdminMock({
      claims: [claim],
      storageRows: [ownedObject],
      storageRemoveThrows: new Error("Private Storage exception"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("processes multiple discovery pages without skipping objects", async () => {
    const objects = Array.from({ length: 450 }, (_, index) =>
      makeObject(index + 1),
    );

    const { remove, deleteUser, inventory, rpc } = createAdminMock({
      claims: [claim],
      storageRows: objects,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 1,
      retried: 0,
      skipped: 0,
    });

    expect(inventory).toHaveLength(0);
    expect(remove).toHaveBeenCalledTimes(3);
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);

    const discoveryCalls = rpc.mock.calls.filter(
      ([name]) => name === "list_account_storage_objects",
    );

    expect(discoveryCalls.length).toBe(4);
    expect(discoveryCalls[0]?.[1]).toMatchObject({
      p_after_id: null,
      p_limit: 200,
    });
    expect(discoveryCalls[1]?.[1]).toMatchObject({
      p_after_id: objects[199].id,
      p_limit: 200,
    });
    expect(discoveryCalls[2]?.[1]).toMatchObject({
      p_after_id: objects[399].id,
      p_limit: 200,
    });
    expect(discoveryCalls[3]?.[1]).toMatchObject({
      p_after_id: null,
      p_limit: 1,
    });
  });

  it("handles objects in multiple buckets independently", async () => {
    const first = makeObject(1, {
      bucket_id: "bucket-one",
    });
    const second = makeObject(2, {
      bucket_id: "bucket-two",
    });

    const { storage, remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: [first, second],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(storage.from).toHaveBeenCalledWith("bucket-one");
    expect(storage.from).toHaveBeenCalledWith("bucket-two");
    expect(remove).toHaveBeenCalledTimes(2);
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
  });

  it("never sends more than 1,000 entries in a Storage removal request", async () => {
    const objects = Array.from({ length: 450 }, (_, index) =>
      makeObject(index + 1),
    );

    const { remove } = createAdminMock({
      claims: [claim],
      storageRows: objects,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(
      remove.mock.calls.every(([, entries]) => entries.length <= 1000),
    ).toBe(true);
  });

  it("completes exactly 2,000 objects without an unnecessary retry", async () => {
    const objects = Array.from({ length: 2000 }, (_, index) =>
      makeObject(index + 1),
    );

    const { remove, deleteUser, inventory, rpc } = createAdminMock({
      claims: [claim],
      storageRows: objects,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 1,
      retried: 0,
      skipped: 0,
    });

    expect(inventory).toHaveLength(0);
    expect(remove).toHaveBeenCalledTimes(10);
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);

    expect(rpc).toHaveBeenCalledWith(
      "list_account_storage_objects",
      {
        p_user_id: claim.user_id,
        p_after_id: objects[1999].id,
        p_limit: 1,
      },
    );
  });

  it("retries when more than 2,000 objects remain", async () => {
    const objects = Array.from({ length: 2001 }, (_, index) =>
      makeObject(index + 1),
    );

    const { remove, deleteUser, inventory, rpc } = createAdminMock({
      claims: [claim],
      storageRows: objects,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
      skipped: 0,
    });

    expect(inventory).toHaveLength(1);
    expect(inventory[0]?.id).toBe(objects[2000].id);
    expect(remove).toHaveBeenCalledTimes(10);
    expect(deleteUser).not.toHaveBeenCalled();

    expect(rpc).toHaveBeenCalledWith(
      "release_account_deletion_claim",
      expect.objectContaining({
        p_error_code: "STORAGE_CLEANUP_FAILED",
      }),
    );
  });

  it("validates the lease before every Storage batch and before Auth deletion", async () => {
    const objects = Array.from({ length: 450 }, (_, index) =>
      makeObject(index + 1),
    );

    const { rpc, remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: objects,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(remove).toHaveBeenCalledTimes(3);
    expect(deleteUser).toHaveBeenCalledTimes(1);

    const validationOrders = rpc.mock.invocationCallOrder.filter(
      (_, index) =>
        rpc.mock.calls[index]?.[0] ===
        "validate_account_deletion_claim",
    );

    expect(validationOrders).toHaveLength(5);

    for (const removeOrder of remove.mock.invocationCallOrder) {
      expect(
        validationOrders.some((validationOrder) => validationOrder < removeOrder),
      ).toBe(true);
    }

    expect(
      validationOrders[validationOrders.length - 1],
    ).toBeLessThan(deleteUser.mock.invocationCallOrder[0]);
  });

  it("stops before the next Storage batch when lease validation fails", async () => {
    const objects = Array.from({ length: 450 }, (_, index) =>
      makeObject(index + 1),
    );

    const { rpc, remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: objects,
      validateResults: [true, true, false],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
      skipped: 0,
    });

    expect(remove).toHaveBeenCalledTimes(1);
    expect(deleteUser).not.toHaveBeenCalled();

    expect(rpc).toHaveBeenCalledWith(
      "release_account_deletion_claim",
      expect.objectContaining({
        p_error_code: "STORAGE_CLEANUP_FAILED",
      }),
    );
  });

  it("does not delete Auth if a new owned object appears during cleanup", async () => {
    const newlyCreatedObject = makeObject(2, {
      name: "newly-created/during-cleanup.png",
    });

    const { remove, deleteUser, inventory } = createAdminMock({
      claims: [claim],
      storageRows: [ownedObject],
      injectAfterRemove: newlyCreatedObject,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).toHaveBeenCalledTimes(1);
    expect(inventory).toHaveLength(1);
    expect(inventory[0]?.id).toBe(newlyCreatedObject.id);
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("does not delete Auth if final verification still finds an owned object", async () => {
    const { remove, deleteUser } = createAdminMock({
      claims: [claim],
      storageRows: [ownedObject],
      storageRemoveNoop: true,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("retries if the final Storage verification query fails", async () => {
    const { deleteUser, remove } = createAdminMock({
      claims: [claim],
      storageRows: [ownedObject],
      discoveryError: new Error("Private verification error"),
      discoveryErrorAfterCalls: 2,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
    });

    expect(remove).toHaveBeenCalled();
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("does not delete Auth when the final lease validation fails", async () => {
    const { deleteUser } = createAdminMock({
      claims: [claim],
      validateResults: [true, false],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    expect(deleteUser).not.toHaveBeenCalled();
  });

  it("releases a claim for retry when Auth deletion returns an error", async () => {
    const { rpc, deleteUser } = createAdminMock({
      claims: [claim],
      deleteError: new Error("Private Auth provider error"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      claimed: 1,
      deleted: 0,
      retried: 1,
      skipped: 0,
    });

    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
    expect(rpc).toHaveBeenCalledWith("release_account_deletion_claim", {
      p_user_id: claim.user_id,
      p_lease_token: claim.lease_token,
      p_retry_seconds: 900,
      p_error_code: "AUTH_DELETE_FAILED",
    });
  });

  it("counts the claim as skipped if a failed deletion cannot be released", async () => {
    createAdminMock({
      claims: [claim],
      deleteError: new Error("Private Auth provider error"),
      releaseResult: false,
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 0,
      skipped: 1,
    });
  });

  it("releases a claim safely when Auth deletion throws unexpectedly", async () => {
    const { rpc } = createAdminMock({
      claims: [claim],
      deleteThrows: new Error("Sensitive internal exception"),
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      deleted: 0,
      retried: 1,
      skipped: 0,
    });

    expect(rpc).toHaveBeenCalledWith("release_account_deletion_claim", {
      p_user_id: claim.user_id,
      p_lease_token: claim.lease_token,
      p_retry_seconds: 900,
      p_error_code: "WORKER_UNEXPECTED_ERROR",
    });
  });

  it("does not expose user IDs, lease tokens, or provider errors", async () => {
    createAdminMock({
      claims: [claim],
      deleteError: new Error("Sensitive provider error"),
    });

    const response = await GET(authorizedRequest());
    const responseText = await response.text();

    expect(responseText).not.toContain(claim.user_id);
    expect(responseText).not.toContain(claim.lease_token);
    expect(responseText).not.toContain("Sensitive provider error");
  });
});
