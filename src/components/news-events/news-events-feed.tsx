import { cache, Suspense } from "react";
import { Newspaper } from "lucide-react";
import { Card, CardContent, CardHeader, CardTitle, CardDescription } from "@/components/ui/card";
import { EmptyState } from "@/components/empty-state";
import { Skeleton } from "@/components/ui/skeleton";
import { requireRole } from "@/lib/auth/dal";
import { getNewsEvents } from "@/lib/news-events/queries";
import { DASHBOARD_VIEWER_ROLES } from "@/lib/publishable-content/roles";
import { NewsEventCard } from "./news-event-card";

// React cache() memoizes per request only — never across requests or users,
// so RLS and the viewer's own dismissals still apply on every render. It lets
// a dashboard page start this query early (see preloadNewsEventsFeed) and have the
// feed reuse that in-flight result instead of querying again. centreId is a
// required parameter (pass undefined explicitly) because cache() keys on the
// argument list, so every caller must pass the same number of arguments.
const loadNewsEventsFeed = cache((viewerId: string, centreId: string | undefined) =>
  getNewsEvents(1, centreId, viewerId, true)
);

// Starts the feed query without waiting for it. Call from a dashboard page
// before its own awaits, with the same viewer id and centreId the feed will
// use, so the feed query runs in parallel with the page's other queries
// instead of only after the page has finished rendering.
export function preloadNewsEventsFeed(viewerId: string, centreId: string | undefined) {
  void loadNewsEventsFeed(viewerId, centreId);
}

// Sister of MonthlyHighlightsFeed (src/components/monthly-highlights/) —
// same Card wrapper, same "own centre for Centre Admin / selected centre
// for Super Admin" scoping (see getNewsEvents), same scrollable-feed
// behavior. Deliberately its own independent widget, never merged with
// Monthly Highlights.
async function NewsEventsList({ centreId }: { centreId?: string }) {
  // Safe to call again here — verifySession is React-cache()'d per request,
  // so this doesn't re-hit the DB; the page's own requireRole already ran.
  const actor = await requireRole(...DASHBOARD_VIEWER_ROLES);
  const { newsEvents } = await loadNewsEventsFeed(actor.id, centreId);

  return newsEvents.length === 0 ? (
    <div className="flex flex-1 items-center justify-center">
      <EmptyState
        icon={Newspaper}
        title="No news or events yet"
        message="Published items will show up here."
      />
    </div>
  ) : (
    // Plain vertical scroll filling the card's stretched height, not a
    // carousel/slider — same social-feed behavior as Monthly
    // Highlights.
    <div className="flex flex-1 flex-col gap-4 overflow-y-auto pr-1">
      {newsEvents.map((item) => (
        <NewsEventCard key={item.id} newsEvent={item} />
      ))}
    </div>
  );
}

// The header is static, so it renders immediately; only the list waits on
// the feed query. The Suspense boundary lets the dashboard's stat cards
// stream to the browser without waiting for this feed's queries.
export function NewsEventsFeed({ centreId }: { centreId?: string }) {
  return (
    <Card className="flex flex-col rounded-2xl border-border/70 shadow-card">
      <CardHeader>
        <CardTitle>News & Events</CardTitle>
        <CardDescription>Latest news and upcoming events</CardDescription>
      </CardHeader>
      <CardContent className="flex flex-1 flex-col">
        <Suspense fallback={<FeedSkeleton />}>
          <NewsEventsList centreId={centreId} />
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
