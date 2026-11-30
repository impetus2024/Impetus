import { requireRole } from "@/lib/auth/dal";
import { createClient } from "@/lib/supabase/server";
import { buildGreeting } from "@/lib/greeting";
import { getOwnAvatarUrl } from "@/lib/staff/avatar";
import { AppShell } from "@/components/shell/app-shell";

const ROLE_LABEL = {
  centre_admin: "Centre Admin",
  staff: "Staff",
  finance: "Finance",
} as const;

export default async function CentreAdminLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  // Staff/Finance share this entire route tree for viewing — read-only,
  // enforced by RLS (20260803* migrations) and by every mutating Server
  // Action still calling requireRole("centre_admin") alone, never these.
  const profile = await requireRole("centre_admin", "staff", "finance");

  const supabase = await createClient();
  // Both lookups depend only on the profile, so they run concurrently —
  // one database round trip instead of two on every centre-admin page.
  const [{ data: centre }, avatarUrl] = await Promise.all([
    profile.centre_id
      ? supabase.from("centres").select("name").eq("id", profile.centre_id).maybeSingle()
      : { data: null },
    getOwnAvatarUrl(profile.id),
  ]);

  const { title, dateLine } = buildGreeting(profile.full_name || "there", centre?.name);

  return (
    <AppShell
      navKey="centre-admin"
      roleLabel={ROLE_LABEL[profile.role as keyof typeof ROLE_LABEL]}
      userName={profile.full_name || profile.email}
      userEmail={profile.email}
      userAvatarUrl={avatarUrl}
      greetingTitle={title}
      greetingDateLine={dateLine}
    >
      {children}
    </AppShell>
  );
}
