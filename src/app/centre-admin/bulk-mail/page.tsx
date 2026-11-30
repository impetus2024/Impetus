import { requireRole } from "@/lib/auth/dal";
import { createClient } from "@/lib/supabase/server";
import { BulkMailForms } from "./bulk-mail-forms";

// Applies to this page's Server Actions: a bulk send is paced one email at a
// time (see SEND_INTERVAL_MS in actions.ts), so it outlives the default limit.
export const maxDuration = 300;

export default async function BulkMailPage() {
  const profile = await requireRole("centre_admin", "staff", "finance");
  const canSend = profile.role === "centre_admin";

  const supabase = await createClient();
  const { data: batches } = await supabase
    .from("batches")
    .select("id, name")
    .eq("centre_id", profile.centre_id!)
    .eq("is_active", true)
    .order("name");

  return (
    <div className="space-y-6">
      <h1 className="text-2xl font-semibold">Bulk Mail</h1>
      {canSend ? (
        <BulkMailForms batches={batches ?? []} />
      ) : (
        <p className="text-muted-foreground">Only a Centre Admin can send bulk mail.</p>
      )}
    </div>
  );
}
