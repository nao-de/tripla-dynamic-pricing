# Dynamic Pricing Proxy

My solution to [Tripla's backend take-home assignment](https://github.com/umami-dev/interview/tree/main/dynamic-pricing):
a Ruby on Rails service that provides hotel room rates to users while respecting
the tight constraints of the expensive pricing model behind it.

This README was written **before the implementation** (it is the first commit) and
serves as the design document the rest of the commit history builds against. Every
design choice below carries its reasoning and its cost; the assumptions are listed
exactly as they were decided.

Three companion documents: [SOLUTION_FAQ.md](SOLUTION_FAQ.md) — the questions
a reviewer is most likely to ask, answered directly; [CODEBASE_GUIDE.md](CODEBASE_GUIDE.md)
— written *last*, a plain-English map of the code as actually built (start
there to continue development); and this file, the *why* behind it all.

## TL;DR

The assignment gives us an impossible-looking mismatch: users will ask for hotel
prices 10,000+ times a day, but the pricing service behind us only allows 1,000
calls a day — and any price we hand out must be under 5 minutes old.

Two observations dissolve the mismatch. First, there are only 36 possible price
questions (4 seasons × 3 hotels × 3 rooms). Second, the pricing service answers
all 36 in a single call. So: keep all 36 prices saved in our database with
timestamps, serve every user from that saved copy, and only when it goes stale
does exactly one request — enforced by a lock — make one call to re-fetch all 36.
That's at most one call per 5-minute window: ~288 a day, well under 1,000, no
matter what users do.

The rest is defense against a deliberately unreliable service: it hangs, lies
("success" with an error inside), and randomly fails — so every call gets a
2-second limit, three quick tries, and a doubling wait between failed rounds
(capped at 5 minutes) so even a day-long outage can't burn the quota. When we
truly can't get a fresh price, users get an honest, specific error — never a
stale number, never a hang.

## How to build, run, and test

Everything runs in Docker; you don't need Ruby installed. The pricing model
(`rate-api`) runs as its own container alongside the app.

```bash
# Build and start both containers (the app on :3000, the pricing model on :8080)
docker compose up -d --build

# Ask for a price
curl 'http://localhost:3000/api/v1/pricing?period=Summer&hotel=FloatingPointResort&room=SingletonRoom'

# Run the full test suite
docker compose exec interview-dev ./bin/rails test

# Run one test file
docker compose exec interview-dev ./bin/rails test test/controllers/pricing_controller_test.rb
```

Valid parameter values — `period`: Summer, Autumn, Winter, Spring · `hotel`:
FloatingPointResort, GitawayHotel, RecursionRetreat · `room`: SingletonRoom,
BooleanTwin, RestfulKing.

What the API returns: a success is
`{"rate":"61800","fetched_at":"2026-08-10T04:41:49Z"}` — the rate is always
text, and `fetched_at` (UTC) is when that rate was fetched from the pricing
model, so consumers can judge its age. Failures return
`{"error":"<one clear sentence>"}` with 400 for invalid parameters, 504 when
the pricing model timed out, 503 when fresh rates are knowingly unavailable
for a while (with a `Retry-After` header when the wait is known), and 502 for
other upstream failures.

Note: the pricing model allows **1,000 requests per day** and resets that counter
when its container restarts (`docker compose restart rate-api`) — useful during
development.

## The problem

The scaffold this started from contacts the pricing model **every single time** a
user asks for a price. That cannot work: users will ask at least 10,000 times a
day, and our single access token is allowed only 1,000 calls a day. The saving
grace, from the brief: a fetched price stays **valid for 5 minutes**. So the real
job is to reuse each fetched price for its full 5-minute lifetime — while staying
honest when the pricing model (which is deliberately flaky) hangs, fails, or lies
about succeeding.

(One word used throughout: "upstream" means the pricing model — the service
sitting behind ours.)

## What we learned about the pricing API before designing

All verified against the live container, not just read from its documentation:

- One endpoint: `POST /pricing`, authenticated by a fixed token header.
- **1,000 requests per day per token**, hard stop. Over the limit it returns
  HTTP 429 "Rate limit exceeded (1000/day)". Failed calls count too.
- It accepts a **list** of combinations in one request — all 36 at once works and
  counts as a single request against the allowance.
- Only 36 combinations exist: 4 seasons × 3 hotels × 3 room types.
- It **misbehaves on purpose** (measured over ~1,100 test calls; overall roughly
  1 call in 4 fails one way or another):
  - ~1 in 14 calls stalls — one observed hanging a full 120 seconds. The original
    scaffold sets no time limit, so it would hang right along with it.
  - ~1 in 10 calls returns HTTP 200 ("success") with an error *inside the body*
    (`"status": "error"`). The scaffold checked only the HTTP status, so it
    treated these as success and then crashed reading prices that aren't there.
  - ~1 in 14 calls fails outright with HTTP 500.
  - The price field's type is inconsistent: sometimes the number `55200`,
    sometimes the text `"55600"`.
  - Healthy calls answer in under 30 milliseconds.

## How it works

```mermaid
flowchart LR
    U["User request"] -->|"period, hotel, room"| C["Controller: validate params"]
    C --> S["PricingService"]
    S -->|"read"| DB[("stored_rates: 36 rows with fetched_at")]
    DB -->|"fresh, under 5 min"| OK["200: rate + fetched_at"]
    S -->|"stale or missing"| R["RateRefreshService: one shared refresh"]
    R -->|"one batched call, all 36"| API["rate-api: 1,000 calls/day"]
    R -->|"save all 36"| DB
    R -->|"failure"| E["clear error: 504 / 503 / 502"]
```

Almost every request takes the top path — one database read, no network. When
refreshes succeed, at most 288 requests a day (one per 5-minute window) take
the bottom path, and simultaneous ones share that single refresh. During
failure stretches more requests reach the bottom path, but almost all are
refused instantly by the hold at zero upstream cost. The full
file-by-file tour lives in [CODEBASE_GUIDE.md](CODEBASE_GUIDE.md).

## The design

Seven decisions shape this service. Each lists the real alternative considered
and the cost accepted — the choices are deliberate, not defaults.

### 1. A refresh fetches all 36 rates in one call, not just the one requested

A day contains 288 five-minute stretches. If each of the 36 combinations went
stale and was fetched separately in every stretch, that could cost 36 × 288 =
10,368 calls a day — ten times the allowance. Fetching all 36 together costs the
same single unit of allowance and means at most one refresh per stretch: 288 a
day before retries. This is the decision everything else stands on.
**Cost:** each refresh does work for combinations nobody may ask about (36 rows —
negligible).
**Known limit:** fetch-everything only makes sense while the whole catalog fits
in one call. If combinations grew into the thousands, refreshing all of them for
one stale row would become wasteful or impossible. The natural next step is to
split the catalog into groups (say, by hotel) and refresh only the group
containing the stale rate — still one batched call per group. The daily
arithmetic then caps how many groups can refresh per 5-minute window, so beyond
a few groups the constraint itself has to change: a larger allowance, or the
pricing model pushing rate changes to us instead of us polling it.

### 2. Refresh happens on demand, not on a schedule

The first user to find the saved prices stale triggers the refresh; everyone else
keeps reading the saved copy. A background job refreshing every 5 minutes would
spare that one user the wait, but needs job infrastructure the scaffold doesn't
have, and calls upstream even with zero traffic. A third option — refreshing
*ahead* of expiry at minute 4 — was rejected because ~360 refreshes × 3 tries =
1,080 exceeds the 1,000-call allowance. Genuinely a close call; the scheduled
variant is the natural next step at scale.
**Cost:** requests arriving during a refresh wait for it — milliseconds normally,
up to ~6.4 seconds while a refresh is failing at its worst (the arithmetic is in
decision 6).

### 3. Saved prices live in the existing SQLite database, not memory or Redis

Program memory is wiped by every restart (each restart would then burn avoidable
upstream calls) and goes silently wrong the moment a second copy of the app runs.
Redis solves the same problems but is a whole new service for 36 rows — the brief
warns against over-engineering by name. A plain table (`stored_rates`) survives
restarts, is shared, and is easy to test. One honest limit: the *prices* stay
correct across multiple app copies, but the refresh *lock* (decision 7) is
in-memory and does not — this design assumes one copy of the app, which is what
the provided setup runs.
**Cost:** a migration and a disk read per request instead of a memory read.

### 4. Stale prices + unreachable upstream = a clear error, never a stale price

The brief states the 5-minute rule as absolute, and separately asks for
descriptive error messages — both point the same way.
**Cost:** during an upstream outage longer than 5 minutes, we serve errors
instead of prices.

### 5. Every upstream failure gets a named error, mapped to a status and message

One client detects every trick the pricing model plays — including "HTTP 200 but
actually an error" — and raises a distinctly named error for each. The web layer
maps each to a status code and a human-readable message: 504 when the pricing
model timed out; 503 when fresh rates are knowingly unavailable for a while
(the daily allowance is spent, lookups are paused after repeated failures, or
a rate was missing from a partial response); 502 for everything else upstream —
including the cases that are really our own configuration's fault, where the
message admits so. This also separates failures
worth retrying from ones that can never succeed on retry (bad token, invalid
request, spent allowance), which are not retried.
**Cost:** a handful of small error classes.

### 6. Retries are two-tiered — three quick tries inside a refresh, a doubling wait between failed refreshes

- **Tier 1, inside one refresh:** up to 3 tries, a fixed 200ms pause between
  them (a doubling pause was considered and dropped as over-engineering: with
  only two pauses it buys ~100ms in a corner case), each
  with a **2-second limit**. Why 2? Both directions are argued from
  measurements. Not shorter: healthy calls answered in under 30ms on an idle
  machine, but under real load everything slows, and a tight limit produces
  FALSE timeouts on healthy calls — each costing a retry (spent allowance,
  added wait) for nothing; 2s is a ~60× margin over the slowest healthy call
  observed. Not longer: each extra second is multiplied by 3 tries into the
  worst-case freeze window, and there is nothing to wait for past 2s — the
  observed distribution is bimodal, answers in milliseconds or stalls measured
  in minutes. The limit is env-tunable (RATE_API_TIMEOUT_SECONDS), and the
  structured logs record every call's duration, so production data can revise
  the number.
  Ceiling per refresh in the observed stall mode: 3 × 2s + 0.4s = **6.4
  seconds**. (Connecting has its own separate 2s limit; a hung *connection*
  could add up to 2s more per try, but these containers talk over one machine's
  local network, where connects are instant — the observed stalls are all
  stalled *responses*.) No random extra
  waits ("jitter") — jitter spreads out many competing retriers, and the lock in
  decision 7 guarantees there is only ever one.
- **Tier 2, between refreshes:** when a whole refresh fails, a waiting period
  starts before anyone may try again: 1s, doubling each consecutive failure, up
  to a **maximum of 300 seconds**, reset by any success. Requests arriving
  during the wait get an immediate clear error at zero upstream cost.

The 300-second maximum sets how fast an outage can spend calls. Counting cycles:
the doubling gaps (1s … 256s) fit ~9 failed refreshes in the first ~8½ minutes,
then one per 300s — ~295 refreshes in a 24-hour outage, × 3 tries = **~885
calls: even a full-day outage cannot spend the whole allowance.** An ordinary day
with the measured 1-in-4 per-try failure rate costs ~400 calls. A tighter cap
(60s) would notice recovery sooner but spends 180 calls/hour — a 5–6 hour outage
would drain the day.

We deliberately do **not** keep our own call counter: the upstream already
rejects call 1,001 itself, so a counter would just move the same cliff earlier
while preventing nothing. One caveat kept in writing rather than hidden: an
upstream failing in just the wrong rhythm (its occasional successes resetting our
waits) can push us past 1,000 — then the upstream's own limiter takes over and we
serve clear "allowance spent" errors until its daily reset. Degraded, but
graceful and honest.

### 7. While a refresh is running, everyone waits for it and shares its result — including failure

This pattern has a name: **request coalescing** (also called single-flight) —
many identical requests collapse into one upstream call whose result everyone
shares. If 100 requests arrive at the same moment on stale prices, exactly
**one** upstream call goes out; the other 99 wait and react to its outcome. When it
fails, they all get that failure — they do not take turns retrying. Why:

1. The leader's answer is the freshest possible answer to the exact question
   every waiter has — it just asked, three times, milliseconds ago.
2. If waiters retried in turn, the lock would protect nothing: 100 waiters × 3
   tries = 300 calls, single file.
3. It would break the tier-2 waiting rule the moment we made it.
4. A shared fast error beats a queued slow one.

Mechanically: the lock is in the app process's memory (assumes one app copy —
see decision 3). The waiting-period clock and last error live in a small database
row so they survive restarts and development-mode code reloading, and so a
waiting request can show the *specific* error rather than a generic one.

## Assumptions

Where the brief is silent, these were decided deliberately (per the assignment
FAQ's "make a reasonable assumption, document it, and move forward"):

1. **Stale + unreachable → error, not a stale answer.** The 5-minute rule reads
   as absolute. If the business prefers availability, a bounded grace period is a
   small change.
2. **Prices are always returned as text** (e.g. `"55200"`), hiding the upstream's
   number/text inconsistency. The existing tests already expected text.
3. **The 5-minute clock starts when we send the try that succeeds** — so a
   price's stated age can only ever be an overestimate. A price is stale the
   moment its age reaches 300 seconds.
4. **Retry limits are tunable constants** — 3 tries, 2s per call, 300s maximum
   wait — chosen from measured behavior, not guesses.
5. **Bursty traffic is fine** — users read from our database, so traffic shape
   doesn't change how often we call upstream.
6. **The app runs as one copy** (what the provided Docker setup runs), which is
   what makes the in-memory lock sound. Scaling to several copies is the point
   where Redis takes over both the stored prices and the lock.

## Testing plan

Two ground rules: every commit ships the tests for its own behavior, and the
automated tests never talk to the real pricing model — its failures are random,
and random failures make tests flaky. All upstream behavior is faked in tests;
the real model is exercised by hand before submission.

Four layers:

1. **Client tests** — one test per observed failure mode (timeout, HTTP 500,
   spent allowance, bad token, invalid request, "success"-with-error-body,
   unreadable response), each proving the right named error; plus the
   number-vs-text normalization.
2. **Storage and refresh tests** — freshness at 299/300/301 seconds using time
   travel; a refresh saves all 36 rates; retries stop at 3; non-retryable errors
   are not retried; the waiting-period sequence tested as a pure calculation.
3. **The race test** — many threads hit the service on stale prices at once; a
   fake client holds the first caller mid-call until all threads have arrived;
   assert exactly one upstream call. Its proof standard: it must **fail** when
   the lock is removed.
4. **End-to-end tests** — fresh copy served with zero upstream calls; stale copy
   triggers exactly one refresh; each failure type returns its specific status
   and message; the scaffold's 7 original tests are preserved (adapted, never
   deleted).

Not automated, on purpose: the real model's random failures (verified by hand
against the live container before submission) and the real 1,000-call daily limit
(verified once during planning — spending 1,000 calls per test run would be
absurd).

## Observability

Every meaningful event is one parseable log line of `key=value` pairs
(`lib/event_log.rb` — no logging gem, 26 lines):

```
event=rate_lookup period=Summer hotel=GitawayHotel room=BooleanTwin outcome=served_fresh
event=rate_api_call try=2 duration_ms=1980 outcome=RateApiClient::TimeoutError
event=refresh_hold_started wait_seconds=2 consecutive_failures=2 error=RateApiClient::ServerError
```

So from logs alone you can count the day's upstream calls (`rate_api_call`
lines — the live view of the 1,000-call allowance), the error rate
(`outcome=ok` vs the rest), call latency (`duration_ms` — the data that would
revise the 2-second limit), and each user request's outcome. A failing stretch
reads as: `rate_api_call` lines with error outcomes → `refresh_failed` →
`refresh_hold_started` → `refresh_refused_on_hold` lines (zero upstream cost)
until a success resets the hold. No secrets are ever logged.

## Not implemented, and why

Considered and deliberately rejected — the priority was a simple, robust,
well-tested solution to the core problem:

- **Redis or memcached** — a whole new service to hold 36 rows the existing
  SQLite database handles; it becomes right at multi-process scale (decision 3).
- **A background refresh job** (cron/ActiveJob) — meets no requirement the
  on-demand refresh doesn't, and adds job infrastructure the scaffold lacks.
- **A circuit-breaker library** — the two-tier retry design IS a small circuit
  breaker, written and tested here in a few dozen lines; the dependency was
  rejected, not the idea.
- **A self-imposed daily call counter** — challenged in review and dropped: the
  rate API already rejects call 1,001 itself, so a counter just moves the same
  cliff earlier while preventing nothing.
- **A metrics endpoint or request tracing** (Prometheus, OpenTelemetry etc.) —
  the structured logs carry the same numbers a metrics endpoint would, and with
  one process and one external call per request there are no cross-service
  hops for a trace to connect; neither has a consumer in this exercise.
- **Rate limiting or authentication on our own endpoint** — not asked for; the
  scarce resource is the upstream token, which the design already protects.
- **Multi-token workarounds** — the single-token limit is the exercise, not an
  obstacle to route around.

## What I'd do next

1. **A wire-format test** — a tiny local HTTP server asserting the exact
   request body and headers the client sends (the suite fakes the client, so
   the wire format is verified by hand today).
2. **A scheduled refresh** if a latency guarantee ever appears — it removes the
   one-user wait per window at the cost of job infrastructure.
3. **Redis for the rates and the lock** when the app runs as more than one
   process — the documented boundary of the current design.
4. **Group-based fetching** if the catalog outgrows one batched call
   (the "Known limit" under decision 1).

Two earlier entries on this list — the outcome-publication ordering seam and
unretried mid-exchange connection drops — were fixed after the adversarial
review pass rather than left documented (review round 12).

## How this design was reviewed

This design went through twelve recorded review rounds — eight before any
code was written, four during and after implementation — and the review
changed it materially; it was not a first draft accepted as-is:

- A full rewrite for plain language (round 1).
- Four clarifying questions that added the `fetched_at` response field, the
  no-retry rule for unrecoverable errors, and the first outage-protection design
  (round 2).
- "Defend it, don't do it because it's standard" dropped jitter as cargo-cult and
  replaced a crude fixed 5-minute cooldown (rounds 3–4). A proposed self-imposed
  call counter was challenged — "what does stopping at 950 actually prevent?" —
  and dropped when the honest answer was "nothing the upstream doesn't already
  do."
- The two-tier retry structure and the waiters-share-the-leader's-failure rule
  were pinned down in writing (round 5).
- An independent fresh-context review found the lock unspecified, the worst-case
  wait understated (whole-app freeze during a failing refresh), and one wrong
  number ("at most 864" — actually ~885 once the doubling ramp is counted). All
  three fixed (round 6).
- Documentation moved to the first commit, commits split smaller, this testing
  plan added (round 7); commit names and terminology de-jargoned — including
  renaming the "cache" to plain "stored rates," since nothing here is a caching
  product (round 8).
- During implementation: a plain-English codebase guide was added as the final
  commit (round 9), and the in-refresh pauses were simplified from doubling to
  a fixed 200ms after a "keep it simple unless it earns its keep" challenge —
  the doubling bought ~100ms in a corner case (round 10).
- After validation, an adversarial "interviewer questions" pass found the one
  real hole in the design: a persistently incomplete API answer counted as
  success, so every request for the missing rate could trigger its own
  refresh — unbounded spending, the exact thing the design exists to prevent.
  Fixed (round 11): an incomplete answer keeps the rates it did return but
  counts as a failed round, so the doubling pause paces further attempts; and
  after any failed refresh the serving code re-checks the store, so a rate
  that DID arrive is served rather than errored about.
- The same pass closed the remaining known seams (round 12): a refresh round's
  outcome is now published before its bookkeeping (a failing status write can
  no longer hand waiters the wrong result), connections that die mid-exchange
  are retried like other transient failures, and rates stamped in the future
  (a backward clock correction) count as stale.

## AI assistance disclosure

Per the assignment FAQ: this solution was developed with **Claude Code** (Anthropic's
CLI agent) as the implementation partner, in a plan-first workflow:

- **What the AI did:** explored the scaffold; probed the live rate-api container
  to measure its real failure behavior (the 120s stalls, the 200-with-error
  responses, the quota reset, the failure rates above); drafted the design
  document; and writes the implementation commits.
- **What the human did:** held design authority throughout the twelve review
  rounds. Specified the request-coalescing semantics (simultaneous requests
  must consume the in-flight refresh's result, never retry in turn); asked the
  question that exposed the original outage design's unbounded spending, and
  drove its replacement with the doubling pause; killed two proposed
  mechanisms (jitter, a self-imposed call counter) by requiring each to
  justify what it actually prevented; chose the final shape of the
  incomplete-response fix from weighed alternatives — rejecting a version
  that would have tripled the healthy-day call cost; set the plain-language
  standard every document follows and restructured the commit plan
  (documentation first, smaller steps); commissioned the adversarial review
  that found the design's one real hole, and decided seam by seam what got
  fixed versus defended; and reviewed every commit's diff before it landed.
- **Workflow:** development ran on a custom LLM harness — a set of scripted
  workflows the agent must follow — in three gated stages. *Plan*: the brief
  distilled into traceable requirements and a commit sequence written before
  any code, revised through the recorded review rounds. *Execute*: one commit
  at a time, each carrying its own tests, each stopping for human review of
  the diff before landing. *Validate*: the README followed literally from a
  clean clone, and every requirement matched to a named test. On top of the
  stages, fresh-context AI reviewers — given only the diff and the
  requirements, never the implementation conversation — audited the design
  before coding began and the finished code after.

This section is kept current: if the workflow changes in later commits, this
description changes with it.
