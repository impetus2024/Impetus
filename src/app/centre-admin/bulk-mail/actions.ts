"use server";

import * as z from "zod";
import { requireRole } from "@/lib/auth/dal";
import { createClient } from "@/lib/supabase/server";
import { createAdminClient } from "@/lib/supabase/admin";
import { generatePasswordSetupLink } from "@/lib/auth/provision-user";
import { sendCustomEmail, sendPasswordResetLinkEmail } from "@/lib/email/send";
import { consumeAttempt, RATE_LIMIT_UNAVAILABLE_MESSAGE } from "@/lib/auth/rate-limit";
import { logError, logWarning } from "@/lib/logger";

// One send at a time, spaced out: Resend's default API limit is a few
// requests per second per team, and a burst over it fails the overflow.
const SEND_INTERVAL_MS = 550;
// Keeps one action inside the page's maxDuration (500 × ~0.55s ≈ 4.6 min).
const MAX_RECIPIENTS = 500;
const PAGE_SIZE = 1000;
const ID_CHUNK = 100;

export type BulkMailState =
  | { error?: string; result?: { sent: number; failed: number; total: number } }
  | undefined;

type Recipient = { email: string; name: string; profileId: string | null };

const BatchIdSchema = z.uuid().optional();

const CustomEmailSchema = z.object({
  audience: z.enum(["parents", "players"], { error: "Choose who to send to." }),
  batchId: BatchIdSchema,
  // Single line: a subject is a header, never multi-line.
  subject: z
    .string()
    .trim()
    .min(1, { error: "Title is required." })
    .max(200, { error: "Title must be 200 characters or fewer." })
    .refine((s) => !/[\r\n]/.test(s), { error: "Title must be a single line." }),
  body: z
    .string()
    .trim()
    .min(1, { error: "Email body is required." })
    .max(10000, { error: "Email body must be 10,000 characters or fewer." }),
});

const PasswordResetSchema = z.object({
  audience: z.literal("parents", { error: "Choose who to send to." }),
  batchId: BatchIdSchema,
});

function batchIdFrom(formData: FormData) {
  const value = formData.get("batchId");
  return typeof value === "string" && value !== "" && value !== "all" ? value : undefined;
}

function dedupeByEmail(recipients: Recipient[]): Recipient[] {
  const seen = new Map<string, Recipient>();
  for (const r of recipients) {
    const key = r.email.trim().toLowerCase();
    if (key && !seen.has(key)) seen.set(key, r);
  }
  return [...seen.values()];
}

// Parents linked to an active player of this centre (optionally in one
// batch). Which parents are eligible is decided on the Centre Admin's own
// RLS-scoped client; the service-role client is used only to read those
// parents' profiles, which Centre Admin RLS doesn't expose (same as
// players/actions.ts).
async function parentRecipients(centreId: string, batchId?: string): Promise<Recipient[]> {
  const supabase = await createClient();
  const parentIds = new Set<string>();

  for (let from = 0; ; from += PAGE_SIZE) {
    const query = batchId
      ? supabase
          .from("parent_player_links")
          .select("parent_id, players!inner(is_active, player_batches!inner(batch_id))")
          .eq("centre_id", centreId)
          .eq("players.is_active", true)
          .eq("players.player_batches.batch_id", batchId)
      : supabase
          .from("parent_player_links")
          .select("parent_id, players!inner(is_active)")
          .eq("centre_id", centreId)
          .eq("players.is_active", true);

    const { data, error } = await query.order("parent_id").range(from, from + PAGE_SIZE - 1);
    if (error) throw error;
    for (const row of data) parentIds.add(row.parent_id);
    if (data.length < PAGE_SIZE) break;
  }

  const ids = [...parentIds];
  const admin = createAdminClient();
  const recipients: Recipient[] = [];
  for (let i = 0; i < ids.length; i += ID_CHUNK) {
    const { data, error } = await admin
      .from("profiles")
      .select("id, email, full_name")
      .in("id", ids.slice(i, i + ID_CHUNK))
      .eq("role", "parent")
      .eq("is_active", true);
    if (error) throw error;
    for (const p of data) recipients.push({ email: p.email, name: p.full_name, profileId: p.id });
  }
  return dedupeByEmail(recipients);
}

// Active players of this centre that have their own email on file.
async function playerRecipients(centreId: string, batchId?: string): Promise<Recipient[]> {
  const supabase = await createClient();
  const recipients: Recipient[] = [];

  for (let from = 0; ; from += PAGE_SIZE) {
    const query = batchId
      ? supabase
          .from("players")
          .select("name, email, player_batches!inner(batch_id)")
          .eq("player_batches.batch_id", batchId)
      : supabase.from("players").select("name, email");

    const { data, error } = await query
      .eq("centre_id", centreId)
      .eq("is_active", true)
      .not("email", "is", null)
      .order("id")
      .range(from, from + PAGE_SIZE - 1);
    if (error) throw error;
    for (const p of data) {
      if (p.email) recipients.push({ email: p.email, name: p.name, profileId: null });
    }
    if (data.length < PAGE_SIZE) break;
  }
  return dedupeByEmail(recipients);
}

// Shared gate for both actions: Centre Admin only (Staff/Finance can view the
// page but never send), plus a per-admin budget since one call emails a
// whole centre.
async function authorize(): Promise<{ centreId: string; error?: undefined } | { error: string }> {
  const centreAdmin = await requireRole("centre_admin");
  if (!centreAdmin.centre_id) return { error: "Your account isn't linked to a centre." };

  const rateLimit = await consumeAttempt(`bulkmail:${centreAdmin.id}`);
  if (rateLimit.unavailable) return { error: RATE_LIMIT_UNAVAILABLE_MESSAGE };
  if (rateLimit.limited) {
    return {
      error: `Too many bulk sends — try again in ${rateLimit.retryAfterMinutes} minute${rateLimit.retryAfterMinutes === 1 ? "" : "s"}.`,
    };
  }
  return { centreId: centreAdmin.centre_id };
}

async function sendToAll(
  recipients: Recipient[],
  send: (r: Recipient) => Promise<void>
): Promise<BulkMailState> {
  if (recipients.length === 0) return { error: "No recipients with an email address found." };
  if (recipients.length > MAX_RECIPIENTS) {
    return {
      error: `${recipients.length} recipients is more than the ${MAX_RECIPIENTS} allowed in one send — filter by batch.`,
    };
  }

  let sent = 0;
  let failed = 0;
  for (const [index, r] of recipients.entries()) {
    if (index > 0) await new Promise((resolve) => setTimeout(resolve, SEND_INTERVAL_MS));
    try {
      await send(r);
      sent++;
    } catch (err) {
      // sendTransactionalEmail already wrote a "failed" email_logs row.
      failed++;
      logWarning(`Bulk mail send failed for ${r.profileId ?? "player"}:`, err);
    }
  }
  return { result: { sent, failed, total: recipients.length } };
}

export async function sendBulkCustomEmail(
  _prev: BulkMailState,
  formData: FormData
): Promise<BulkMailState> {
  const parsed = CustomEmailSchema.safeParse({
    audience: formData.get("audience"),
    batchId: batchIdFrom(formData),
    subject: formData.get("subject"),
    body: formData.get("body"),
  });
  if (!parsed.success) return { error: parsed.error.issues[0]?.message ?? "Invalid input." };

  const auth = await authorize();
  if (auth.error !== undefined) return { error: auth.error };

  const { audience, batchId, subject, body } = parsed.data;
  let recipients: Recipient[];
  try {
    recipients =
      audience === "parents"
        ? await parentRecipients(auth.centreId, batchId)
        : await playerRecipients(auth.centreId, batchId);
  } catch (err) {
    logError(`Bulk mail: failed to load ${audience} for centre ${auth.centreId}:`, err);
    return { error: "Failed to load recipients — try again." };
  }

  return sendToAll(recipients, (r) =>
    sendCustomEmail({ to: r.email, subject, body, recipientProfileId: r.profileId, centreId: auth.centreId })
  );
}

export async function sendBulkPasswordReset(
  _prev: BulkMailState,
  formData: FormData
): Promise<BulkMailState> {
  const parsed = PasswordResetSchema.safeParse({
    audience: formData.get("audience"),
    batchId: batchIdFrom(formData),
  });
  if (!parsed.success) return { error: parsed.error.issues[0]?.message ?? "Invalid input." };

  const auth = await authorize();
  if (auth.error !== undefined) return { error: auth.error };

  let recipients: Recipient[];
  try {
    recipients = await parentRecipients(auth.centreId, parsed.data.batchId);
  } catch (err) {
    logError(`Bulk mail: failed to load parents for centre ${auth.centreId}:`, err);
    return { error: "Failed to load recipients — try again." };
  }

  return sendToAll(recipients, async (r) => {
    const resetUrl = await generatePasswordSetupLink(r.email);
    if (!resetUrl) throw new Error("Could not generate a password reset link.");
    await sendPasswordResetLinkEmail({
      to: r.email,
      fullName: r.name,
      resetUrl,
      recipientProfileId: r.profileId,
      centreId: auth.centreId,
    });
  });
}
