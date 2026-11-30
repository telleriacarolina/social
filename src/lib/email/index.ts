import "server-only";

import { sendResendEmail } from "./resend";
import { MailError, type MailInput } from "./types";

export { MailError };
export type { MailInput };

export async function sendEmail(input: MailInput): Promise<void> {
  await sendResendEmail(input);
}
