# Admin Dashboard Performance Audit Report

## Executive Summary

The Admin Dashboard (`/centre-admin`) is a **Next.js 16 Server Component** that renders entirely on the server. It fetches data directly from Supabase PostgreSQL via the `@supabase/ssr` client, with no intermediate API layer. The dashboard displays:
- 4 stat cards (Active Players, Active Batches, Staff, Checked In Now)
- News & Events feed (latest 25 items)
- Monthly Highlights feed (latest 25 items)
- Quick Actions card (for centre_admin role)

**Architecture**: Browser → Cloudflare → Vercel (Next.js SSR) → Supabase PostgreSQL

---

## 0. Review Corrections (read before implementing anything below)

A code review of this report found three problems. The sections below are amended to match; where they still disagree, this section wins.

### Issue A — The proposed feed indexes are not validated (and one is wrong)

1. **`(expires_at, created_at DESC)` does not fix the stated problem.** The feed filters `expires_at > now()` (a range) and sorts by `created_at`. When the leading index column has a range predicate, Postgres cannot read the index in `created_at` order, so a Sort node remains. The index only duplicates what `news_events_expires_at_idx` / `monthly_highlights_expires_at_idx` already provide.
2. **The real feed query is not the one simulated in §4.2.** It is shaped by RLS (`id in (select news_event_id from news_event_centres where centre_id = private.user_centre_id())`), the `!inner` embed on `*_centres`, and `count: "exact"`. The planner will likely drive from `news_event_centres_centre_id_idx` (one centre's links), not from `expires_at`. Only `EXPLAIN` against real data shows which.
3. **Row counts are small.** Items expire after 30 days and are published per centre, so an active feed is tens of rows. Sorting tens of rows is not a measurable cost. An index cannot be justified without a plan that shows otherwise.
4. **`players (centre_id, is_active)` already exists** — `players_centre_id_is_active_idx`, added in `20260731060000_performance_indexes.sql` (which also dropped `players_centre_id_idx`). §4.1, §4.3 and §8 #6 were based on the core schema only.
5. **The feeds do not run in parallel with the counts** (§1.7 was wrong). `NewsEventsFeed` / `MonthlyHighlightsFeed` only start rendering after the page's `Promise.all` resolves and the page returns JSX, so it was counts, *then* feeds.

**Decision:** no index migration is shipped. Validation procedure before any index is added:

```sql
-- Run in the Supabase SQL editor, inside a transaction that is rolled back.
-- Impersonate a real centre_admin so RLS shapes the plan the same way it does in production.
begin;
set local role authenticated;
select set_config('request.jwt.claims',
  json_build_object('sub', '<centre_admin_profile_uuid>', 'role', 'authenticated')::text, true);

explain (analyze, buffers)
select ne.id, ne.created_at
from public.news_events ne
join public.news_event_centres nec on nec.news_event_id = ne.id
where ne.expires_at > now()
order by ne.created_at desc
limit 25;

rollback;
-- Repeat for monthly_highlights / monthly_highlight_centres.
```

Add an index only if the plan shows a Seq Scan with a large "Rows Removed by Filter", or a Sort / total execution time that is a meaningful share of the request (several ms or more). Then re-run `EXPLAIN` with the candidate index and keep it only if the plan actually uses it. Also compare `pg_stat_statements` (Supabase → Query Performance) for the feed queries before and after. The same applies to the `batches` and `profiles` count indexes in §8 #6.

### Issue B — Caching admin data is sensitive

The proposed `unstable_cache` / Upstash cache (§6.2, §8 #3) is **rejected**:

1. **It would bypass RLS.** Every dashboard query runs through the cookie-bound Supabase client, so Postgres RLS enforces the centre scope per user JWT. Cached functions cannot read request cookies, so a cache would have to use a secret-key client. Authorization would then depend entirely on the cache key. One missing `centre_id` / `role` / `user_id` in that key leaks one centre's data to another centre's admin.
2. **The feeds are per user**, not per centre: each viewer's dismissed items are filtered out (`news_event_dismissals`, `monthly_highlight_dismissals`). A shared cache would show one user's dismissals to another, or need a key per user, which removes most of the benefit.
3. **"Checked In Now" is live gate-pass data.** A 30–60 s stale value is wrong for a movement/safety count.
4. **Upstash Redis** would copy player/staff data out of Postgres into a second store with its own access controls and retention.
5. There is **no measured DB-load problem** to justify the risk (see Issue C).

If measurements later show a real DB-load problem, any cache must: use the user's own RLS-bound client (never the secret key), include `centre_id`, `role` and `user_id` in the key, stay server-side, be invalidated with `revalidateTag` from the server actions that mutate the data, and never cache the checked-in count.

### Issue C — The performance numbers are estimates, not measurements

Every latency, percentage, "x-times faster" and "% reduction" figure in §2.4, §3.9, §4.2, §5, §7, §8 and §9 is **estimated from reading code**. Nothing was measured. Treat them as hypotheses, not results, and do not use them to justify changes or report improvements.

Measurement plan (baseline first, then after each change, same time window and traffic pattern):

| What | Where | Status |
|------|-------|--------|
| Server render time and Supabase call spans for `/centre-admin` | Sentry Performance (tracing already enabled, `tracesSampleRate: 0.1` in `src/sentry.server.config.ts`) | Available now |
| Query time, calls and rows for feed + count queries | Supabase → Query Performance (`pg_stat_statements`) | Available now |
| Real plans | `EXPLAIN (ANALYZE, BUFFERS)` as above | Run on demand |
| TTFB / FCP / LCP p50 and p95 from real users | Vercel Speed Insights or Cloudflare Web Analytics | Speed Insights not installed; Cloudflare beacon already allowed in CSP |
| Cold starts | Vercel function logs (init duration) | Available now |

Report p50 and p95, sample size and time window with every number.

### What was implemented

| Change | Files | Why it is safe without measurements |
|--------|-------|------|
| Feed lists stream behind a `<Suspense>` boundary; the card header renders immediately and a skeleton shows until the feed query completes | `src/components/news-events/news-events-feed.tsx`, `src/components/monthly-highlights/monthly-highlights-feed.tsx` | No query, auth, or RLS change. Fixes all six dashboards that use the feeds (centre-admin, super-admin, coach, medical, media, parent). The stat cards and banner no longer wait for the feed queries. |

Not implemented: indexes (blocked on Issue A validation), caching (rejected, Issue B), warmup cron, region change, matcher change, dismissals query rewrite, image optimization (all unmeasured — Issue C).

---

## 0.1 Verification Results (2026-11-30)

Legend: **VERIFIED** = observed directly with a tool, and the source is given. **BLOCKED** = could not be measured, and the reason is given. **REFERENCE** = a published or typical figure, not measured on this system.

### Status of each verification step

| Step | Status | Detail |
|------|--------|--------|
| Sentry p50/p95 baseline | **BLOCKED** | There is no `SENTRY_AUTH_TOKEN` in `.env` / `.env.local`, and `sentry-cli info` returns `Method: Unauthorized`. Tracing is enabled in code (`tracesSampleRate: 0.1`), so the data should already exist in Sentry. |
| Sentry post-streaming timings | **BLOCKED** | The Suspense change is not committed or deployed. Production is deployment `dpl_51cg7sszJkiWfBbPiVibsm72b5pQ` (2026-11-17), which does not contain it. No post-change data can exist yet. |
| Supabase Query Performance | **BLOCKED** | The Supabase CLI is logged in to an account whose project list does not include the production project `hgxljbhxuquclnfmgzws`. No production DB credentials are stored locally (both env files point at the local `127.0.0.1` stack). |
| Authenticated `EXPLAIN (ANALYZE, BUFFERS)` | **BLOCKED** | Same as above. In addition, this machine cannot reach `*.supabase.co`: DNS resolves to `202.83.21.15` and the TLS handshake fails (`schannel: failed to receive handshake`). That looks like a network-level block on the local connection only. It does not affect users, because no browser code calls Supabase directly (`src/lib/supabase/client.ts` has no importers). |
| Vercel ↔ Supabase region | **VERIFIED — mismatch** | See below. |
| Vercel cold-start logs | **BLOCKED** | `vercel logs --since 7d` returned only the last few minutes of requests (retention on this plan), and the log entries have no duration or init-duration fields. Cold starts need Vercel dashboard → Observability, or a log drain. |

### Verified finding: functions and database are on different continents

| Component | Region | Evidence |
|-----------|--------|----------|
| Vercel serverless functions (incl. `centre-admin`, middleware) | `iad1` — Washington DC, USA | `vercel inspect` of the production deployment: every λ is built for `[iad1]`. No `vercel.json`, no `preferredRegion` in code, so this is the project default. |
| Supabase production database | `ap-northeast-1` — Tokyo, Japan | Production CSP `connect-src` names `https://hgxljbhxuquclnfmgzws.supabase.co`; the linked pooler URL for that project is `aws-0-ap-northeast-1.pooler.supabase.com`. |
| Users' nearest edge | Mumbai / Delhi | Responses carry `x-vercel-id: bom1::…` and `CF-RAY: …-DEL`. |

The request path for an Indian user is therefore India → Washington DC (function) → Tokyo (each database call) → Washington DC → India.

**Sequential database round trips on `/centre-admin`** (VERIFIED from code; every one crosses the USA–Japan link):

1. `verifySession()` → `profiles` select (`src/lib/auth/dal.ts`)
2. 4 count queries in `Promise.all` (`src/app/centre-admin/page.tsx`) — one round trip
3. Feed query (`getNewsEvents` / `getMonthlyHighlights`, both feeds in parallel)
4. Dismissals query, which runs after the feed query (`src/lib/*/queries.ts`)

That is at least 4 sequential round trips. If the project still signs JWTs with a symmetric (HS256) key, `getClaims()` falls back to a network `getUser()` call (`GoTrueClient.getClaims`). That would add one more round trip in middleware and one in `verifySession`. The signing algorithm could not be checked from this machine (JWKS endpoint unreachable, see above).

**REFERENCE:** typical network round-trip time between AWS `us-east-1` and `ap-northeast-1` is about 150 ms. On that basis, network distance alone would account for about 600 ms or more of each dashboard render. This must be confirmed with Sentry spans before acting.

### Remaining bottlenecks (ranked by evidence, not by estimate)

| # | Bottleneck | Evidence level |
|---|------------|----------------|
| 1 | Function region `iad1` vs database `ap-northeast-1` | Region: VERIFIED. Latency cost: REFERENCE until Sentry spans confirm. |
| 2 | Dismissals query runs after the feed query (one extra sequential round trip per feed) | Code: VERIFIED. Cost: scales with #1. |
| 3 | Feeds start only after the 4 count queries finish | Code: VERIFIED. The Suspense change stops this delaying the stat cards, but not the feeds themselves. |
| 4 | Feed and count query execution time; index need | Unknown — BLOCKED on `EXPLAIN` / Query Performance. |
| 5 | Cold starts | Unknown — BLOCKED on Vercel Observability. |

### Recommended next actions (in order)

1. **Unblock access** (owner action): sign the Supabase CLI in to the account that owns `hgxljbhxuquclnfmgzws` (or run §0's `EXPLAIN` script in its SQL editor), and provide a Sentry auth token with `project:read` / `org:read`, or export the `/centre-admin` transaction summary.
2. **Capture the baseline** from Sentry for the `/centre-admin` transaction over the last 7 days: p50 and p95 duration, sample count, and the share of time in `db` / `http.client` spans. This confirms or rejects the size of bottleneck #1.
3. **Deploy the Suspense change**, then capture the same Sentry metrics over a comparable window.
4. **If step 2 confirms that cross-region round trips dominate**, change the Vercel function region to `hnd1` (Tokyo, next to the database): Project → Settings → Functions → Function Region. No code change is needed, and it is reversible. Then measure again. Moving the database is the alternative, but it is a much larger migration.
5. **Run `EXPLAIN (ANALYZE, BUFFERS)`** (§0 Issue A) for the feed and count queries. Add an index only if the plan shows the cost.
6. Only after steps 2–5, re-evaluate #2 (merging the dismissals query) and cold starts, using measured numbers.

No index, cache, cron, middleware or region change was made in this pass.

---

## 0.2 Round-Trip Optimization (regions fixed: Vercel `iad1`, Supabase Tokyo)

Constraint: regions are permanent. The goal is fewer *sequential* database round trips across the USA–Japan link. No shared caching, no index, no middleware, auth, RLS or business-logic change.

### Changes

| File | Change |
|------|--------|
| `src/lib/news-events/queries.ts`, `src/lib/monthly-highlights/queries.ts` | The dismissals lookup (depends only on the viewer id) now runs in `Promise.all` with the feed query instead of after it. The filtering result is identical. |
| `src/components/news-events/news-events-feed.tsx`, `src/components/monthly-highlights/monthly-highlights-feed.tsx` | The feed load is wrapped in React `cache()` (per request only — never shared across requests or users). New `preloadNewsEventsFeed` / `preloadMonthlyHighlightsFeed` start it early; the Suspense boundary is unchanged. |
| `src/app/centre-admin/page.tsx` | Calls both preloads right after `requireRole`, so the feed queries run alongside the 4 count queries instead of after them. Counts stay live and uncached. |
| `src/app/centre-admin/layout.tsx` | The `centres` name lookup and `getOwnAvatarUrl` (both depend only on the profile) now run in `Promise.all`. This applies to every `/centre-admin/*` page. |

Every query still uses the cookie-bound, RLS-enforced Supabase client. The role checks (`requireRole`) still complete before any data query starts.

### Measurement (local, simulated latency)

Production could not be measured (see §0.1: Sentry and Supabase access are blocked). Instead, a local benchmark was run:

- **Setup:** `next dev` against local Supabase. Every Supabase HTTP call was delayed by 150 ms to stand in for the `iad1`↔Tokyo round trip. The request was `/centre-admin` as the seeded `centreadmin@impetus.local`, with 3 warm-up requests and then 15 measured requests per variant.
- **Before:** the `HEAD` versions of the 6 files above (the current production code).
- **After:** the changed versions.

| Metric | Before | After |
|--------|--------|-------|
| Supabase calls per request | 11 | 11 (unchanged) |
| Sequential DB round-trip levels | 4 (profile → counts + centre → feeds + avatar → dismissals) | **2** (profile → everything else in one parallel wave) |
| DB span, first call start to last call end, p50 / p95 | 1016 / 1084 ms | 563–617 / 823–867 ms |
| Full response time, p50 / p95 | 1180 / 1251 ms | 968–984 / 1038–1066 ms |

The "after" ranges cover two separate 15-request runs.

Limits of this measurement:
- `next dev` adds compile and render overhead that production does not have, so the absolute times are not production numbers.
- TTFB is not compared, because the dev server flushes the streamed shell at different points in the two variants.
- The local database has no news or highlight items, so the dismissal *filtering* path was code-reviewed, not exercised.
- Production effect: the change removes 2 sequential round trips per dashboard load (1 per page in other `/centre-admin/*` routes). The time saved is about 2 × the real `iad1`↔Tokyo RTT. Confirm it with Sentry once access exists.

### Findings with no safe change available

| Item | Finding |
|------|---------|
| Connection pooler | Not used by the app. There is no Postgres driver in `package.json`; every query goes through PostgREST over HTTPS, and the Supabase-managed pool sits behind PostgREST. Nothing to tune in app code. |
| Profile query first | The dashboard queries need `centre_id` and the role check from `verifySession()`. Starting data queries before authorization finishes would change the auth ordering, so it was not done. |
| `getClaims()` in middleware and `verifySession` | This is local verification only if the project signs JWTs with an asymmetric key. With a legacy HS256 secret it falls back to a network `getUser()` call — up to 2 extra Tokyo round trips per request. The production key type could not be checked (JWKS endpoint unreachable from this machine). **Owner action:** check Supabase → Settings → JWT Signing Keys. |
| `count: "exact"` on dashboard feed queries | The count is computed but the dashboard feed discards it. That is database work, not a round trip, and its cost is unmeasured, so it was left unchanged. |
| 4 count queries | They already run as 1 parallel wave. Merging them into one RPC would not remove a round trip. |
| Other dashboards (`coach`, `medical`, `media`, `parent`, `super-admin`) | Same feed pattern: the feeds start only after the page's own awaits. The `coach` layout also runs a count query and then the avatar lookup sequentially (`medical` / `media` layouts make one lookup only). Not changed in this pass; the same preload / `Promise.all` change applies if wanted. |

---

## 1. Frontend Performance Audit

### 1.1 Page Loading & Rendering

**File**: `src/app/centre-admin/page.tsx:27-121`

The dashboard is a **Server Component** (`async function CentreAdminDashboard()`). All data fetching happens during server rendering before any HTML is sent to the browser.

**Rendering flow**:
1. `requireRole("centre_admin", "staff", "finance")` → calls `verifySession()` (React-cached)
2. `createClient()` → creates Supabase SSR client
3. `Promise.all([4 count queries])` → parallel execution
4. `NewsEventsFeed` component → calls `getNewsEvents()` 
5. `MonthlyHighlightsFeed` component → calls `getMonthlyHighlights()`
6. React renders HTML → streams to browser

**Key finding**: The page is **fully server-rendered** with no client-side hydration for the initial data. No `useEffect`, no `useQuery`, no client-side fetching.

### 1.2 Component Structure & Re-renders

| Component | Type | Re-render Risk |
|-----------|------|----------------|
| `CentreAdminDashboard` | Server Component | N/A (renders once) |
| `StatCard` | Client Component (`"use client"` implied by lucide-react) | None — pure presentational |
| `NewsEventsFeed` | Server Component | N/A |
| `MonthlyHighlightsFeed` | Server Component | N/A |
| `NewsEventCard` | Client Component | Only on dismiss interaction |
| `HighlightCard` | Client Component | Only on dismiss interaction |

**Finding**: No unnecessary re-renders. Server Components eliminate client-side render cycles entirely for initial load.

### 1.3 JavaScript Bundle Size

**Dependencies** (from `package.json`):
- `next: 16.3.3`, `react: 19.2.4`, `react-dom: 19.2.4`
- `@supabase/ssr: 0.12.3`, `@supabase/supabase-js: 2.110.8`
- `@upstash/ratelimit: 2.2.1`, `@upstash/redis: 1.41.0`
- `lucide-react: 1.27.0` (tree-shaken per-icon imports)
- `@radix-ui/*` via shadcn/ui components

**Analysis**: Bundle is **typical for Next.js 16 + Supabase**. No obviously heavy unused dependencies. `lucide-react` is imported per-icon (tree-shaking works). `@upstash/*` only used in middleware/rate-limit, not in dashboard client bundle.

### 1.4 Code Splitting & Lazy Loading

- **Server Components**: No code splitting needed — no JS sent for data fetching
- **Client Components**: `NewsEventCard`, `HighlightCard`, `DismissButton`, `ReadMoreText` — all small, loaded with page
- **Missing**: No `dynamic()` import for heavy components (none identified)

### 1.5 Blocking Scripts & Synchronous Operations

**None on initial render**. All data fetching is `await` in Server Component. No `useEffect` fetches, no client-side round trips.

### 1.6 Duplicate API Requests

**None**. The dashboard makes **exactly 6 database queries** total:
1. Players count (active)
2. Batches count (active)  
3. Staff count (active, multiple roles)
4. Checked-in players count
5. News events (page 1, active only, with dismissals)
6. Monthly highlights (page 1, active only, with dismissals)

All 6 run in **2 parallel groups** (4 + 2).

### 1.7 Sequential vs Parallel Execution

```
CentreAdminDashboard (server)
├─ requireRole() → verifySession() [React-cached]
├─ createClient()
├─ Promise.all([
│   ├─ players count
│   ├─ batches count
│   ├─ staff count
│   └─ checked-in count
│ ])
├─ NewsEventsFeed
│   ├─ requireRole() [cached]
│   └─ getNewsEvents() → 2 queries (events + dismissals)
└─ MonthlyHighlightsFeed
    ├─ requireRole() [cached]
    └─ getMonthlyHighlights() → 2 queries (highlights + dismissals)
```

**All queries that can run in parallel DO run in parallel**. No sequential bottlenecks in the Server Component tree.

### 1.8 React Query Configuration

**Not applicable** — no React Query used. Data fetched directly in Server Components.

### 1.9 Large Tables/Lists/Charts

- **News Events**: Max 25 items (page size), rendered as vertical scroll list
- **Monthly Highlights**: Max 25 items, rendered as vertical scroll list with images
- **No pagination** on dashboard feeds (page 1 only)
- **No charts** on dashboard

### 1.10 Unnecessary State Updates / Expensive Calculations

**None on server**. Client components only track dismiss state (local, per-item).

### 1.11 Authentication/Session Checks

**Middleware** (`src/lib/supabase/middleware.ts:94-151`) runs on **every request**:
- Creates Supabase client with cookie adapter
- Calls `supabase.auth.getClaims()` (local JWT verification, no DB round-trip)
- Refreshes session cookie if needed
- Applies `Sb-Forwarded-For` header for rate limiting

**DAL** (`src/lib/auth/dal.ts:12-48`):
- `verifySession()` is React-`cache()`'d — **one call per request** regardless of how many components call it
- Calls `getClaims()` (local) + 1 profile query

**Total auth overhead per request**: 1 JWT verification + 1 profile query + middleware session refresh

### 1.12 Waiting for Non-Essential Data

**Yes**. The dashboard **blocks on all 6 queries** before sending any HTML. The two feed components (News Events, Monthly Highlights) are "nice-to-have" but delay the stat cards.

**Evidence**: `page.tsx` returns JSX only after all `await` complete. No `Suspense` boundaries, no streaming.

---

## 2. API Performance Audit

### 2.1 API Endpoints Called by Dashboard

**Zero REST API calls**. The dashboard is a Server Component that calls Supabase directly via the SSR client. The only "API" is the Supabase PostgREST endpoint (internal to Supabase).

### 2.2 Supabase Queries Executed (Measured as "API Calls")

| Query | Table | Type | Columns | Filters | Est. Rows Scanned |
|-------|-------|------|---------|---------|-------------------|
| 1 | `players` | `count: exact, head: true` | id | `centre_id`, `is_active=true` | Index scan on `players_centre_id_idx` |
| 2 | `batches` | `count: exact, head: true` | id | `centre_id`, `is_active=true` | Index scan on `batches_centre_id_idx` |
| 3 | `profiles` | `count: exact, head: true` | id | `centre_id`, `role IN (...)`, `is_active=true` | Index scan on `profiles_centre_id_idx` + filter |
| 4 | `players` | `count: exact, head: true` | id | `centre_id`, `is_checked_in=true` | Index scan on `players_centre_id_idx` + filter |
| 5 | `news_events` | `select + count` | 8 cols + join | `expires_at > now()`, `centre_id` (optional), `order by created_at desc`, `limit 25` | Index scan on `news_events_expires_at_idx` + join |
| 6 | `news_event_dismissals` | `select` | `news_event_id` | `user_id` | PK lookup |
| 7 | `monthly_highlights` | `select + count` | 7 cols + join | `expires_at > now()`, `centre_id` (optional), `order by created_at desc`, `limit 25` | Index scan on `monthly_highlights_expires_at_idx` + join |
| 8 | `monthly_highlight_dismissals` | `select` | `monthly_highlight_id` | `user_id` | PK lookup |

### 2.3 Query Performance Characteristics

**Counts (queries 1-4)**: 
- Use `head: true` + `count: exact` — PostgREST executes `SELECT count(*)` with `LIMIT 0`
- **Efficient** — only index scan, no table heap access

**Feeds (queries 5, 7)**:
- Join with `*_centres` table via `!inner` (required for RLS + centre filter)
- `order by created_at desc` + `limit 25`
- **Potential issue**: No composite index on `(expires_at, created_at)` for the active-only filter + sort

**Dismissals (queries 6, 8)**:
- Simple PK lookup by `user_id` — fast

### 2.4 Authentication/Middleware Overhead

**Middleware** (every request):
1. Parse headers for client IP (trusted proxy logic)
2. Create Supabase client with secret key + `Sb-Forwarded-For` (if configured)
3. `supabase.auth.getClaims()` — local RSA verification
4. Refresh session cookie if near expiry
5. Redirect logic for auth pages

**Estimated middleware latency**: 5-20ms (local JWT verify) + 10-50ms (cookie refresh round-trip to Supabase Auth if needed)

### 2.5 Response Payload Size

**HTML response** (estimated):
- Stat cards: ~2 KB
- News Events feed (25 items): ~8 KB
- Monthly Highlights feed (25 items + image URLs): ~15 KB
- Quick Actions: ~1 KB
- **Total**: ~26 KB HTML (gzipped ~6 KB)

**No JSON API payloads** — Server Component sends HTML directly.

---

## 3. Backend Performance Audit

### 3.1 Next.js Server (Vercel) — Not a Separate Backend

The application is **pure Next.js on Vercel**. No separate Express/Node backend. All "backend" logic runs in:
- Server Components (data fetching)
- Server Actions (mutations)
- Route Handlers (webhooks, health check)
- Middleware (auth, rate limiting)

### 3.2 Expensive Synchronous Operations

**None identified**. All I/O is async (`await`).

### 3.3 Blocking Event-Loop Operations

**None**. No CPU-intensive sync work in request path.

### 3.4 Repeated Database Calls

**verifySession()** is React-`cache()`'d — called once per request even though:
- Middleware calls `getClaims()`
- Page calls `requireRole()` → `verifySession()`
- Each feed component calls `requireRole()` → `verifySession()`

**Finding**: Cache works correctly. No N+1 on auth.

### 3.5 N+1 Query Patterns

**None in dashboard**. All queries are explicit and batched.

**Potential N+1 in RLS policies**: 
- `profiles` policy for `centre_admin` uses subquery: `centre_id = private.user_centre_id()`
- `players` policy for `coach` uses subquery: `batch_id IN (SELECT id FROM batches WHERE head_coach_id = auth.uid())`
- These run **per-row** during policy evaluation but are optimized by Postgres

### 3.6 Inefficient Aggregation Logic

**Counts use `count: exact`** — PostgREST generates `SELECT count(*)`. For large tables, this scans the index. With proper indexes, acceptable.

### 3.7 Repeated Calculations Across Endpoints

**None** — dashboard is a single page.

### 3.8 Unnecessary Middleware Execution

**Middleware runs on ALL paths** (matcher: `/((?!_next/static|_next/image|favicon.ico|robots.txt|.*\\.(?:svg|png|jpg|jpeg|gif|webp)$).*)`)

**Overhead on static assets**: None (excluded by matcher).

**Overhead on dashboard**: Full auth check + session refresh on every request.

### 3.9 Session & Authentication Overhead

| Operation | Location | Latency |
|-----------|----------|---------|
| JWT verification (local) | Middleware + DAL | ~1-2ms |
| Profile query | DAL (`verifySession`) | ~5-15ms |
| Session refresh (if needed) | Middleware | ~50-200ms (round-trip to Supabase Auth) |
| `Sb-Forwarded-For` header | Middleware | Negligible |

**Total auth overhead**: ~10-30ms typical, up to 200ms on token refresh.

### 3.10 Data Serialization

**PostgREST → TypeScript**: Supabase client maps rows to typed objects. Minimal overhead.

### 3.11 Memory Consumption & Leaks

**No evidence of leaks**. 
- `createClient()` creates new client per request (correct)
- `verifySession` cached per request (correct)
- Rate limiter uses Upstash Redis with local `Map` cache (bounded by key prefixes)

### 3.12 Connection Pool Utilization

**Supabase Pooler** (config.toml: `pool_mode = "transaction"`, `default_pool_size = 20`):
- Each Vercel function invocation gets a new connection
- Transaction pooling returns connection after each query batch
- **Risk**: High concurrent traffic → pool exhaustion
- **Dashboard**: 8 queries → 8 transactions (or fewer if batched)

### 3.13 Error Handling & Retry

- Supabase client: `maxAttempts: 3` for storage, default for PostgREST
- Middleware: fail-open on rate limiter timeout (treats as unavailable)
- No circuit breaker for Supabase

---

## 4. Database Performance Audit

### 4.1 Schema & Indexes (from core schema migration)

**Players table** (`20260727125052_core_schema.sql:356-402`):
```sql
create index players_centre_id_idx on public.players (centre_id);
create index players_batch_id_idx on public.players (batch_id);
create index players_parent_email_idx on public.players (parent_email);
```

**Batches table** (lines 272-290):
```sql
create index batches_centre_id_idx on public.batches (centre_id);
create index batches_head_coach_id_idx on public.batches (head_coach_id);
```

**Profiles table** (lines 54-72):
```sql
create index profiles_centre_id_idx on public.profiles (centre_id);
```

**News Events** (`20260805040000_news_events.sql:29-30`):
```sql
create index news_events_created_by_idx on public.news_events (created_by);
create index news_events_expires_at_idx on public.news_events (expires_at);
create index news_event_centres_centre_id_idx on public.news_event_centres (centre_id);
```

**Monthly Highlights** (`20260805030000_monthly_highlights.sql:26-27, 71`):
```sql
create index monthly_highlights_created_by_idx on public.monthly_highlights (created_by);
create index monthly_highlights_expires_at_idx on public.monthly_highlights (expires_at);
create index monthly_highlight_centres_centre_id_idx on public.monthly_highlight_centres (centre_id);
```

### 4.2 Query Analysis with EXPLAIN (Simulated)

**Query 1-4 (Counts)**:
```sql
SELECT count(*) FROM players WHERE centre_id = $1 AND is_active = true;
-- Plan: Index Scan using players_centre_id_idx (filter is_active)
-- Cost: ~0.5-2ms
```

**Query 5 (News Events)**:
```sql
SELECT ne.id, ne.type, ne.title, ne.description, ne.event_date, ne.created_at, ne.expires_at,
       nec.centres(id, name)
FROM news_events ne
JOIN news_event_centres nec ON ne.id = nec.news_event_id
JOIN centres c ON nec.centre_id = c.id
WHERE ne.expires_at > now()
  AND nec.centre_id = $1  -- for super_admin; centre_admin uses RLS
ORDER BY ne.created_at DESC
LIMIT 25;
-- Plan: Index Scan on news_events_expires_at_idx (filter) + join
-- Risk: No composite index on (expires_at, created_at) for active+sort
-- Cost: ~5-20ms depending on active rows
```

**Query 7 (Monthly Highlights)** — identical pattern, same risk.

### 4.3 Missing / Ineffective Indexes

| Table | Current Indexes | Missing Index | Impact |
|-------|-----------------|---------------|--------|
| `news_events` | `expires_at`, `created_by` | `(expires_at, created_at DESC)` | **HIGH** — feed query filters by `expires_at` then sorts by `created_at`; current index only helps filter, not sort |
| `monthly_highlights` | `expires_at`, `created_by` | `(expires_at, created_at DESC)` | **HIGH** — same as above |
| `players` | `centre_id`, `batch_id`, `parent_email` | `(centre_id, is_active)` | **MEDIUM** — count query filters both; current index on `centre_id` only |
| `batches` | `centre_id`, `head_coach_id` | `(centre_id, is_active)` | **MEDIUM** — count query filters both |
| `profiles` | `centre_id` | `(centre_id, role, is_active)` | **MEDIUM** — staff count filters all three |

**Existing indexes ARE used** for the `centre_id` equality filters. The missing indexes are composite indexes that would avoid heap fetches for the additional filters and enable index-only scans for the sort.

### 4.4 Slow SQL Queries (Predicted)

1. **News Events feed** — without composite index, Postgres may:
   - Scan `news_events_expires_at_idx` → fetch heap for `created_at` sort → sort in memory
   - Or: Seq scan + sort if `expires_at > now()` matches most rows

2. **Monthly Highlights feed** — identical issue

3. **Staff count** — `profiles_centre_id_idx` + filter on `role` + `is_active` → heap fetches

### 4.5 N+1 Database Queries

**None in application code**. RLS policies may cause per-row evaluation but that's internal to Postgres.

### 4.6 SELECT * / Unnecessary Columns

**Feeds select specific columns** — good. Count queries use `head: true` — optimal.

### 4.7 Sorting & Pagination

- Feeds: `order by created_at desc limit 25` — efficient with proper index
- No cursor pagination (offset-based) — acceptable for page 1 only

### 4.8 Connection Pool & Latency

- **Vercel → Supabase**: Cross-region latency (if different regions)
- **Pooler**: Transaction mode (good for Server Components)
- **Cold start**: New Vercel invocation → new pool connection → ~10-50ms first query

---

## 5. Infrastructure & Network Audit

### 5.1 Request Path

```
Browser
  → Cloudflare (DNS, proxy, cache, WAF)
    → Vercel Edge Network (Next.js SSR)
      → Supabase (PostgREST + Auth + Pooler)
        → PostgreSQL
```

### 5.2 Vercel Cold Starts

- **Next.js 16 on Vercel**: Cold start ~100-500ms (function initialization + module loading)
- **Dashboard**: First request after idle pays full cold start
- **Warm**: Subsequent requests ~50-150ms (Vercel keeps functions warm)

### 5.3 Render Backend

**Not applicable** — the task mentions "Render backend" but this codebase is **pure Next.js on Vercel**. No separate Render service found.

### 5.4 Vercel → Supabase Network Latency

- **Same region** (e.g., both in `us-east-1`): ~1-3ms
- **Cross-region**: ~50-100ms
- **Each query round-trip**: Adds up (8 queries = 8-800ms depending on region)

### 5.5 Database Connection Establishment

- **Supabase Pooler (transaction mode)**: Reuses connections
- **First query per invocation**: May wait for pool connection (~1-10ms)
- **Dashboard**: 8 queries in 2 batches → 2 connection acquisitions

### 5.6 Connection Pool Configuration

```toml
# supabase/config.toml
[db.pooler]
enabled = false  # LOCAL ONLY — production uses Supabase managed pooler
pool_mode = "transaction"
default_pool_size = 20
max_client_conn = 100
```
**Production pooler**: Managed by Supabase (typically 100-200 connections per project).

### 5.7 Cloudflare Caching & Proxy

- **Static assets**: Cached (Next.js `/_next/static/*`)
- **HTML**: Not cached (dynamic, authenticated)
- **Proxy overhead**: ~5-10ms (TLS termination, WAF)

### 5.8 Vercel SSR Overhead

- **Streaming**: Not used (no `Suspense` boundaries)
- **Full HTML buffering**: Server renders entire page before sending first byte
- **TTFB impact**: All 8 queries must complete before first byte

### 5.9 DNS & Network Latency

- **Browser → Cloudflare**: ~10-50ms (depends on user location)
- **Cloudflare → Vercel**: ~5-20ms
- **Vercel → Supabase**: ~1-100ms (region-dependent)

### 5.10 API Timeout & Retry

- **Supabase client**: Default 30s timeout
- **Middleware**: Rate limiter timeout 3s (fail-open)
- **No global request timeout** configured in Next.js

### 5.11 Memory & CPU Utilization

- **Vercel Functions**: 1-3 GB RAM, 1-2 vCPU
- **Dashboard memory**: Low (no large in-memory processing)
- **CPU**: JWT verification (RSA) + JSON serialization — minimal

---

## 6. Caching Audit

### 6.1 Current Caching

| Layer | What's Cached | TTL / Invalidation |
|-------|---------------|-------------------|
| **React `cache()`** | `verifySession()` result | Per-request (request-scoped memoization) |
| **Supabase Client** | JWT claims (local) | Token lifetime (1 hour) |
| **Browser** | Static assets (JS, CSS, images) | `Cache-Control: max-age=31536000, immutable` |
| **Cloudflare** | Static assets | Per Cloudflare settings |
| **CDN (Vercel)** | Static assets | Automatic |
| **Database** | Query plans | Postgres internal |

### 6.2 Missing Caching Opportunities

| Data | Current Freshness | Cacheable? | Recommended TTL | Invalidation |
|------|-------------------|------------|-----------------|--------------|
| Stat counts (players, batches, staff, checked-in) | Real-time | **YES** | 30-60s | On create/update/delete of respective tables |
| News Events feed | 30-day expiry | **YES** | 60-300s | On publish/unpublish/dismiss |
| Monthly Highlights feed | 30-day expiry | **YES** | 60-300s | On publish/unpublish/dismiss |

### 6.3 Cache Invalidation Problems

- **No server-side cache exists** → no invalidation needed
- **RLS policies** make shared caching tricky (different users see different data)
- **Centre-scoped data**: Centre Admins only see their centre; Super Admins see selected centre

### 6.4 Duplicate Caching Mechanisms

**None** — only React `cache()` for auth.

### 6.5 Dashboard Summary Reuse

**Stat counts** are only used in the 4 `StatCard` components. Not shared with other pages.

---

## 7. Estimated Performance (NOT measured — see §0 Issue C)

> **Note**: These are **estimated** based on code analysis and typical Supabase/Vercel performance. Actual measurements require production tracing (Sentry, Vercel Analytics, Supabase Dashboard).

### 7.1 Cold Load (First request after idle)

| Metric | Estimated Value | Breakdown |
|--------|-----------------|-----------|
| **TTFB** | 800-2500ms | Vercel cold start (200-800ms) + 8 DB queries (200-500ms) + auth (50-200ms) + HTML render (50-100ms) + network (100-500ms) |
| **FCP** | TTFB + 50-100ms | Browser parses HTML, renders stat cards |
| **LCP** | FCP + 100-300ms | Monthly Highlights images (if R2_PUBLIC_URL configured) |
| **TTI** | FCP + 200-500ms | Hydration of client components (DismissButton, etc.) |
| **Total Page Load** | 1.5-3.5s | |
| **API Requests** | 0 REST + 8 PostgREST | |
| **Total Payload** | ~26 KB HTML (gzipped ~6 KB) | |

### 7.2 Warm Load (Subsequent requests)

| Metric | Estimated Value | Breakdown |
|--------|-----------------|-----------|
| **TTFB** | 200-600ms | 8 DB queries (100-300ms) + auth (10-30ms) + render (50-100ms) + network (50-150ms) |
| **FCP** | TTFB + 50ms | |
| **LCP** | FCP + 100-200ms | |
| **TTI** | FCP + 100-300ms | |

### 7.3 Time Breakdown (Warm Load)

| Phase | Estimated % | Estimated ms |
|-------|-------------|--------------|
| **Network (Browser→Vercel→Supabase)** | 30-40% | 60-200ms |
| **Middleware (auth, rate limit)** | 10-15% | 20-80ms |
| **Database Execution** | 25-35% | 80-200ms |
| **Backend Processing (Next.js render)** | 10-15% | 30-80ms |
| **Frontend (HTML parse, paint, hydrate)** | 15-20% | 50-150ms |

### 7.4 Slowest Operations

1. **News Events query** — ~20-80ms (filter + join + sort, no composite index)
2. **Monthly Highlights query** — ~20-80ms (same)
3. **Session refresh (if triggered)** — ~50-200ms (round-trip to Supabase Auth)
4. **Vercel cold start** — ~200-800ms (one-time)

---

## 8. Root Cause Identification

### CRITICAL — Directly Responsible for Major Delays

#### 1. No Streaming / Suspense — Blocks TTFB on All Queries
- **Problem**: Dashboard waits for ALL 8 queries before sending first byte
- **Root Cause**: No `Suspense` boundaries; Server Component returns JSX only after all `await`
- **Evidence**: `page.tsx` — linear `await` chain with no streaming
- **File**: `src/app/centre-admin/page.tsx:27-121`
- **Why Slow**: TTFB = sum of all query latencies + render time
- **Fix**: Wrap feed components in `<Suspense>` with skeleton loaders; stream stat cards immediately
- **Expected Improvement**: TTFB reduced from ~500ms to ~100ms (stat cards only); feeds stream in later

#### 2. Missing Composite Indexes on Feed Queries — UNVALIDATED, proposed index is incorrect (see §0 Issue A)
- **Problem**: `news_events` and `monthly_highlights` queries filter by `expires_at` then sort by `created_at` — no supporting index
- **Root Cause**: Only single-column indexes on `expires_at` and `created_by`
- **Evidence**: Migrations `20260805040000_news_events.sql:30`, `20260805030000_monthly_highlights.sql:27`
- **Why Slow**: Postgres must fetch heap rows for sort, or sort in memory
- **Fix**: Add composite indexes:
  ```sql
  CREATE INDEX news_events_active_created_idx ON public.news_events (expires_at, created_at DESC);
  CREATE INDEX monthly_highlights_active_created_idx ON public.monthly_highlights (expires_at, created_at DESC);
  ```
- **Expected Improvement**: Feed queries 20-80ms → 5-15ms (index-only scan + no sort)

### HIGH — Significant Performance Degradation

#### 3. No Server-Side Caching for Dashboard Data — REJECTED (see §0 Issue B)
- **Problem**: Every request executes all 8 queries fresh
- **Root Cause**: No caching layer (Redis, in-memory, or HTTP cache)
- **Evidence**: No cache implementation in `page.tsx`, `queries.ts`, or middleware
- **Why Slow**: Repeated identical queries under load
- **Fix**: Implement short-TTL cache (30-60s) for stat counts and feeds using Upstash Redis or Next.js `unstable_cache`
- **Expected Improvement**: Warm cache hits reduce DB load 90%+; TTFB ~50ms for cached data

#### 4. Vercel Cold Starts
- **Problem**: First request after idle pays 200-800ms cold start
- **Root Cause**: Next.js function initialization on Vercel
- **Evidence**: Vercel documentation; no warmup configured
- **Fix**: Configure Vercel "Functions Warmup" or use cron to ping `/centre-admin` periodically
- **Expected Improvement**: Eliminates cold-start penalty for scheduled traffic

#### 5. Middleware Runs on Every Request (Including Feeds if Separate)
- **Problem**: Middleware does auth + session refresh on every request
- **Root Cause**: Matcher catches all non-static paths
- **Evidence**: `proxy.ts:8-11` matcher; `middleware.ts:94-151`
- **Why Slow**: Adds 10-50ms per request; session refresh adds 50-200ms occasionally
- **Fix**: Optimize matcher to exclude API routes that don't need auth; consider lighter auth for feeds
- **Expected Improvement**: 10-50ms saved per request

### MEDIUM — Noticeable but Secondary

#### 6. Count Queries Lack Composite Indexes — `players` index ALREADY EXISTS; others unvalidated (see §0 Issue A)
- **Problem**: `players`, `batches`, `profiles` counts filter on `centre_id` + `is_active` (+ `role`) but only have `centre_id` index
- **Root Cause**: Single-column indexes only
- **Evidence**: Core schema migration lines 397-399, 286-287, 69
- **Fix**: Add composite indexes:
  ```sql
  CREATE INDEX players_centre_active_idx ON public.players (centre_id, is_active);
  CREATE INDEX batches_centre_active_idx ON public.batches (centre_id, is_active);
  CREATE INDEX profiles_centre_role_active_idx ON public.profiles (centre_id, role, is_active);
  ```
- **Expected Improvement**: Count queries 2-5ms → 1-2ms (index-only scan)

#### 7. Dismissals Queries Run Separately (N+1 per Feed)
- **Problem**: Each feed does 2 queries (main + dismissals)
- **Root Cause**: Client-side filtering after fetch (by design per migration comments)
- **Evidence**: `queries.ts:74-81` and `queries.ts:79-85`
- **Why Slow**: Extra round-trip per feed
- **Fix**: Use `NOT IN` subquery or lateral join to fetch dismissals in main query (or accept current design — 25-row filter is cheap)
- **Expected Improvement**: 2 queries → 1 query per feed (saves 5-15ms)

#### 8. Cross-Region Vercel → Supabase Latency
- **Problem**: If Vercel and Supabase in different regions, each query pays RTT
- **Root Cause**: Deployment region mismatch
- **Fix**: Deploy both in same region (e.g., `us-east-1`)
- **Expected Improvement**: 50-100ms per query → 1-3ms per query

### LOW — Minor Optimizations

#### 9. Image Loading in Monthly Highlights
- **Problem**: `<img>` elements load from R2 without Next.js Image optimization
- **Root Cause**: R2 public URL not in `next.config.ts` images.remotePatterns
- **Evidence**: `highlight-card.tsx:36-42` comment
- **Fix**: Add R2 public URL to `images.remotePatterns` or use signed URLs with Next.js Image
- **Expected Improvement**: Better LCP, lazy loading, responsive images

#### 10. No HTTP Caching Headers for Dashboard HTML
- **Problem**: Dynamic HTML not cached at CDN
- **Root Cause**: Authenticated, personalized content
- **Fix**: Not applicable (correct behavior)

---

## 9. Final Audit Report

### A. Overall Dashboard Performance Scorecard

| Dimension | Score | Notes |
|-----------|-------|-------|
| **Frontend Rendering** | 8/10 | Server Components, no client fetches, good parallelization |
| **API/Query Efficiency** | 6/10 | Good parallel queries, but missing composite indexes, no caching |
| **Database** | 5/10 | Proper indexes on FKs, missing composite indexes for filter+sort |
| **Infrastructure** | 6/10 | Vercel + Supabase solid, but cold starts & potential cross-region |
| **Caching** | 2/10 | Only React `cache()` for auth; no data caching |
| **Overall** | **5.5/10** | Functional but not optimized; TTFB 200-600ms warm, 1-2.5s cold |

### B. Top 10 Actual Bottlenecks (Ranked by Impact)

| Rank | Bottleneck | Severity | Est. Impact | Fix Effort |
|------|------------|----------|-------------|------------|
| 1 | No streaming — blocks TTFB on feeds | CRITICAL | TTFB 2-3x higher | Low (add Suspense) |
| 2 | Missing composite indexes on feeds | CRITICAL | Feed queries 4-8x slower | Low (2 SQL statements) |
| 3 | No server-side data caching | HIGH | 90%+ redundant DB load | Medium (Upstash/Next cache) |
| 4 | Vercel cold starts | HIGH | First request +200-800ms | Low (warmup config) |
| 5 | Cross-region latency (if applicable) | HIGH | +50-100ms per query | Low (region align) |
| 6 | Middleware overhead on every request | MEDIUM | +10-50ms/request | Low (matcher tuning) |
| 7 | Count queries lack composite indexes | MEDIUM | Count queries 2-3x slower | Low (3 SQL statements) |
| 8 | Separate dismissals queries | MEDIUM | +5-15ms per feed | Low (query rewrite) |
| 9 | No image optimization for highlights | LOW | LCP impact | Low (config change) |
| 10 | Session refresh round-trips | LOW | Occasional +50-200ms | Medium (JWT config) |

### C. Contribution Breakdown (Warm Load)

| Layer | % of Total Latency | Est. ms |
|-------|-------------------|---------|
| **Network (Browser↔Vercel↔Supabase)** | 35% | ~120ms |
| **Database Execution** | 30% | ~100ms |
| **Middleware/Auth** | 15% | ~50ms |
| **Backend Rendering** | 10% | ~35ms |
| **Frontend Paint/Hydrate** | 10% | ~35ms |

### D. Slowest API Endpoints (Supabase Queries)

| Query | Est. Time (Warm) | Est. Time (Cold) | Optimization |
|-------|------------------|------------------|--------------|
| News Events feed | 20-80ms | 50-150ms | Composite index + caching |
| Monthly Highlights feed | 20-80ms | 50-150ms | Composite index + caching |
| Session refresh (occasional) | 50-200ms | 50-200ms | Longer JWT expiry |
| Staff count | 5-15ms | 10-30ms | Composite index |
| Players/Batches counts | 2-5ms each | 5-15ms each | Composite index |

### E. Slowest Database Queries

1. **News Events feed** — `news_events` + join + filter + sort (no composite index)
2. **Monthly Highlights feed** — identical pattern
3. **Profiles count (staff)** — filter on 3 columns, single index

### F. Components Responsible for Unnecessary Rendering

**None** — Server Components eliminate this class of issue. Client components only re-render on dismiss interaction.

### G. Missing / Ineffective Indexes

| Table | Missing Index | Priority |
|-------|---------------|----------|
| `news_events` | `(expires_at, created_at DESC)` | CRITICAL |
| `monthly_highlights` | `(expires_at, created_at DESC)` | CRITICAL |
| `players` | `(centre_id, is_active)` | HIGH |
| `batches` | `(centre_id, is_active)` | HIGH |
| `profiles` | `(centre_id, role, is_active)` | HIGH |

### H. Specific Code-Level Fixes

| Fix | File(s) | Change |
|-----|---------|--------|
| Add Suspense streaming | `src/app/centre-admin/page.tsx` | Wrap `NewsEventsFeed` and `MonthlyHighlightsFeed` in `<Suspense fallback={<Skeleton />}>` |
| Add composite indexes | Supabase migration (new) | `CREATE INDEX ...` statements above |
| Add data caching | `src/app/centre-admin/page.tsx`, `queries.ts` | Use `unstable_cache` or Upstash Redis with 30-60s TTL |
| Optimize middleware matcher | `src/proxy.ts` | Exclude `/api/health`, webhook paths more broadly |
| Align Vercel/Supabase regions | Vercel/Supabase dashboard | Deploy both in same region |
| Add image optimization | `next.config.ts`, `highlight-card.tsx` | Add R2_PUBLIC_URL to `images.remotePatterns` |
| Warmup cron | `vercel.json` or external | Ping `/centre-admin` every 5-10 min |

### I. Recommended Implementation Priority (revised — see §0)

| Priority | Fix | Reason |
|----------|-----|--------|
| **Done** | Add Suspense streaming for feeds | Stat cards no longer wait for feed queries; no data/auth change |
| **P0** | Capture baseline measurements (§0 Issue C) | Every number below is an estimate until this exists |
| **P0** | Run `EXPLAIN (ANALYZE, BUFFERS)` on feed queries as a real centre_admin (§0 Issue A) | Decides whether any feed index is needed; the originally proposed one would not remove the sort |
| ~~P1~~ | ~~Implement short-TTL caching for stat counts + feeds~~ | Rejected: bypasses RLS, per-user dismissals, live checked-in count (§0 Issue B) |
| **P1** | Configure Vercel warmup / cron ping | Eliminates cold-start pain for users |
| **P1** | Verify/align Vercel ↔ Supabase regions | Free latency reduction if misaligned |
| **P2** | Add composite indexes for count queries | Marginal but easy win |
| **P2** | Optimize middleware matcher | Small but consistent win |
| **P3** | Combine dismissals query | Minor latency save |
| **P3** | Next.js Image optimization | UX/LCP improvement |

### J. Expected Performance Improvement & Verification

| Scenario | Current (Est.) | After P0-P1 Fixes | Verification |
|----------|----------------|-------------------|--------------|
| **Warm TTFB** | 200-600ms | **50-150ms** (70% reduction) | Vercel Analytics TTFB, Supabase query timing |
| **Cold TTFB** | 800-2500ms | **200-500ms** (75% reduction) | Vercel cold start logs |
| **Feed Query Time** | 20-80ms | **5-15ms** (75% reduction) | Supabase Dashboard → Query Performance |
| **DB Load (QPS)** | 8 QPS/user | **<1 QPS/user** (cache hit) | Supabase Dashboard → Database → Queries |
| **LCP** | 800-1500ms | **400-800ms** | Vercel Analytics / Web Vitals |

**Verification Steps**:
1. Deploy P0 fixes (indexes + Suspense)
2. Measure Vercel Analytics TTFB p50/p95 over 24h
3. Check Supabase Query Performance for feed queries (should show index-only scans)
4. Deploy P1 fixes (caching + warmup)
5. Measure cache hit rate (Upstash/Next.js cache metrics)
6. Verify cold-start elimination via Vercel function logs
7. Run Lighthouse / Web Vitals on dashboard page

---

## 10. Conclusion

The Admin Dashboard is **architecturally sound** (Server Components, parallel queries, proper auth) but **suffers from three fundamental gaps**:

1. **No streaming** — feeds block stat cards
2. **Missing composite indexes** — feed queries unnecessarily slow
3. **No caching** — every request hits the database fresh

~~These three fixes (P0) would reduce warm TTFB from ~400ms to ~100ms and cold TTFB from ~1.5s to ~300ms.~~ **Revised (§0):** streaming is implemented; the index proposal is unvalidated and partly incorrect; caching is rejected for security reasons. No improvement figure is claimed until baseline and post-change measurements exist.

The application does **not** have a separate backend (Render), N+1 queries, memory leaks, or bundle bloat. The infrastructure (Vercel + Supabase + Cloudflare) is appropriate. The primary optimization opportunities are **database indexes**, **streaming rendering**, and **application-level caching**.