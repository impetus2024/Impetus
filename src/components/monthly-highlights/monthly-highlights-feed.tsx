import { cache, Suspense } from "react";
import { Megaphone } from "lucide-react";
import { Card, CardContent, CardHeader, CardTitle, CardDescription } from "@/components/ui/card";
import { EmptyState } from "@/components/empty-state";
import { Skeleton } from "@/components/ui/skeleton";
import { requireRole } from "@/lib/auth/dal";
import { getMonthlyHighlights } from "@/lib/monthly-highlights/queries";
import { getPublicFileUrl } from "@/lib/storage/r2";
import { DASHBOARD_VIEWER_ROLES } from "@/lib/publishable-content/roles";
import { HighlightCard } from "./highlight-card";

// React cache() memoizes per request only — never across requests or users,
// so RLS and the viewer's own dismissals still apply on every render. It lets
// a dashboard page start this query early (see preloadMonthlyHighlightsFeed) and have the
// feed reuse that in-flight result instead of querying again. centreId is a
// required parameter (pass undefined explicitly) because cache() keys on the
// argument list, so every caller must pass the same number of arguments.
const loadMonthlyHighlightsFeed = cache((viewerId: string, centreId: string | undefined) =>
  getMonthlyHighlights(1, centreId, viewerId, true)
);

// Starts the feed query without waiting for it. Call from a dashboard page
// before its own awaits, with the same viewer id and centreId the feed will
// use, so the feed query runs in parallel with the page's other queries
// instead of only after the page has finished rendering.
export function preloadMonthlyHighlightsFeed(viewerId: string, centreId: string | undefined) {
  void loadMonthlyHighlightsFeed(viewerId, centreId);
}

// Dashboard replacement for the old "Recent Activity" card — same Card
// wrapper/grid slot, same className the Centre Admin dashboard's Payments
// card sits next to. RLS scopes a Centre Admin to their own centre
// automatically (see 20260805030000_monthly_highlights.sql); centreId
// narrows further for Super Admin, whose RLS is full-access across every
// centre — see getMonthlyHighlights.
async function MonthlyHighlightsList({ centreId }: { centreId?: string }) {
  // Safe to call again here — verifySession is React-cache()'d per request,
  // so this doesn't re-hit the DB; the page's own requireRole already ran.
  const actor = await requireRole(...DASHBOARD_VIEWER_ROLES);
  const { highlights } = await loadMonthlyHighlightsFeed(actor.id, centreId);
  const canShowImages = Boolean(process.env.R2_PUBLIC_URL);

  return highlights.length === 0 ? (
    <div className="flex flex-1 items-center justify-center">
      <EmptyState
        icon={Megaphone}
        title="No highlights yet"
        message="Published highlights will show up here."
      />
    </div>
  ) : (
    // Plain vertical scroll filling the card's stretched height, not a
    // carousel/slider — reads as a scrollable feed the way a social
    // app's timeline does, instead of a paged widget.
    <div className="flex flex-1 flex-col gap-4 overflow-y-auto pr-1">
      {highlights.map((highlight) => (
        <HighlightCard
          key={highlight.id}
          id={highlight.id}
          title={highlight.title}
          description={highlight.description}
          publishedAt={highlight.created_at}
          imageUrl={
            canShowImages && highlight.image_path
              ? getPublicFileUrl(highlight.image_path)
              : null
          }
        />
      ))}
    </div>
  );
}

// The header is static, so it renders immediately; only the list waits on
// the feed query. The Suspense boundary lets the dashboard's stat cards
// stream to the browser without waiting for this feed's queries.
export function MonthlyHighlightsFeed({ centreId }: { centreId?: string }) {
  return (
    <Card className="flex flex-col rounded-2xl border-border/70 shadow-card">
      <CardHeader>
        <CardTitle>Monthly Highlights</CardTitle>
        <CardDescription>Latest published highlights</CardDescription>
      </CardHeader>
      <CardContent className="flex flex-1 flex-col">
        <Suspense fallback={<FeedSkeleton />}>
          <MonthlyHighlightsList centreId={centreId} />
        </Suspense>
      </CardContent>
    </Card>
  );
}

function FeedSkeleton() {
  return (
    <div className="flex flex-col gap-4" aria-busy="true" aria-label="Loading">
      <Skeleton className="h-24 w-full rounded-xl" />
      <Skeleton className="h-24 w-full rounded-xl" />
      <Skeleton className="h-24 w-full rounded-xl" />
    </div>
  );
}
