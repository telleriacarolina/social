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

const claim: Claim = {
  user_id: "private-user-id-123",
  lease_token: "private-lease-token",
  attempt_count: 1,
  delete_after: "2026-01-01T00:00:00.000Z",
};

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
  renewError?: Error | null;
  validateResult?: boolean;
  validateError?: Error | null;
  deleteError?: Error | null;
  deleteThrows?: Error;
  releaseResult?: boolean;
  releaseError?: Error | null;
} = {}) {
  const {
    claims = [],
    claimError = null,
    renewResult = true,
    renewError = null,
    validateResult = true,
    validateError = null,
    deleteError = null,
    deleteThrows,
    releaseResult = true,
    releaseError = null,
  } = options;

  const rpc = vi.fn(async (name: string) => {
    switch (name) {
      case "claim_account_deletions":
        return { data: claims, error: claimError };

      case "renew_account_deletion_claim":
        return { data: renewResult, error: renewError };

      case "validate_account_deletion_claim":
        return { data: validateResult, error: validateError };

      case "release_account_deletion_claim":
        return { data: releaseResult, error: releaseError };

      default:
        throw new Error(`Unexpected RPC: ${name}`);
    }
  });

  const deleteUser = vi.fn(async () => {
    if (deleteThrows) {
      throw deleteThrows;
    }

    return { data: { user: null }, error: deleteError };
  });

  const admin = {
    rpc,
    auth: {
      admin: {
        deleteUser,
      },
    },
  };

  createAdminClientMock.mockReturnValue(admin);

  return { admin, rpc, deleteUser };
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

  it("deletes a claimed account after renewing and validating its lease", async () => {
    const { rpc, deleteUser } = createAdminMock({
      claims: [claim],
    });

    const response = await GET(authorizedRequest());

    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({
      ok: true,
      claimed: 1,
      deleted: 1,
      retried: 0,
      skipped: 0,
    });

    expect(rpc).toHaveBeenCalledWith("renew_account_deletion_claim", {
      p_user_id: claim.user_id,
      p_lease_token: claim.lease_token,
    });
    expect(rpc).toHaveBeenCalledWith("validate_account_deletion_claim", {
      p_user_id: claim.user_id,
      p_lease_token: claim.lease_token,
    });
    expect(deleteUser).toHaveBeenCalledWith(claim.user_id);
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

  it("does not expose user IDs, lease tokens, or provider errors in its response", async () => {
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
