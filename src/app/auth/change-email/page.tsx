import { redirect } from "next/navigation";

import { ChangeEmailForm } from "@/components/auth/change-email-form";
import { createClient } from "@/lib/supabase/server";

export default async function ChangeEmailPage() {
  const supabase = await createClient();
  const { data, error } = await supabase.auth.getClaims();

  if (error || !data?.claims) {
    redirect("/login?next=/auth/change-email");
  }

  return (
    <main className="page-shell page-shell--auth">
      <ChangeEmailForm />
    </main>
  );
}
