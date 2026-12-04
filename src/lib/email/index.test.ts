// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const { resendMock } = vi.hoisted(() => ({
  resendMock: vi.fn(),
}));

vi.mock("server-only", () => ({}));

vi.mock("./resend", () => ({
  sendResendEmail: resendMock,
}));

import { MailError } from "./types";
import { sendEmail } from "./index";

const message = {
  to: "recipient@example.com",
  subject: "Your notification",
  text: "A trusted application notification.",
};

beforeEach(() => {
  resendMock.mockResolvedValue(undefined);
});

afterEach(() => {
  vi.restoreAllMocks();
  vi.resetAllMocks();
});

describe("sendEmail", () => {
  it("delegates email delivery to Resend", async () => {
    await expect(sendEmail(message)).resolves.toBeUndefined();

    expect(resendMock).toHaveBeenCalledOnce();
    expect(resendMock).toHaveBeenCalledWith(message);
  });

  it("propagates sanitized Resend transport errors", async () => {
    const error = new MailError(
      "delivery",
      "Email delivery failed.",
    );

    resendMock.mockRejectedValue(error);

    await expect(sendEmail(message)).rejects.toMatchObject({
      name: "MailError",
      code: "delivery",
      message: "Email delivery failed.",
    });
  });
});
