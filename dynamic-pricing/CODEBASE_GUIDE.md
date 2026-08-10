# Codebase guide

A map of this project for someone continuing its development — written for a
junior engineer with no prior context, and equally for an AI coding session
orienting itself. The [README](README.md) explains *why* the design is what it
is; this file explains *where everything lives and how it fits together*.

## What this app does, in two sentences

Users ask `GET /api/v1/pricing?period=…&hotel=…&room=…` for a hotel room rate.
We keep all 36 possible rates saved in a local database table and serve from
there; only when a saved rate is older than 5 minutes do we make one batched
call to the external pricing model (`rate-api`, a separate container) to
re-fetch all 36 — because that model allows only 1,000 calls a day.

## The pieces, in the order a request meets them

| File | Owns |
|---|---|
| `app/controllers/api/v1/pricing_controller.rb` | Validates the three query parameters against the catalog lists; renders the rate or maps a failure to its HTTP status (504/503/502) |
| `app/services/api/v1/pricing_service.rb` | The serving flow: fresh stored rate → serve; stale → trigger a refresh → serve or explain. Owns the user-facing error sentences |
| `app/models/stored_rate.rb` | One saved rate per (period, hotel, room) with `fetched_at`; the 5-minute freshness rule (`fresh?`, `VALID_FOR`) |
| `app/services/rate_refresh_service.rb` | Everything about refreshing: the catalog lists, the batched fetch-all-36, retry tier 1 (3 tries, 200ms pauses), and `refresh_shared!` — the request-coalescing entry point (one refresh shared by simultaneous requests) |
| `app/models/refresh_state.rb` | Retry tier 2's bookkeeping: consecutive failures, the doubling hold (1s → 300s cap), last error. One row for the whole app |
| `lib/rate_api_client.rb` | The only code that talks HTTP to the pricing model: 2-second timeout, one named error class per observed failure mode (including "HTTP 200 but the body says error"), rates normalized to text |
| `lib/event_log.rb` | Structured logging: one `event=… key=value` line per event |
| `config/initializers/rate_refresh_coordination.rb` | The in-memory lock + round state for coalescing. An initializer because dev-mode reloading would wipe it from app/ code |

## How a request flows

1. Controller checks the three parameters are present and in the catalog
   (invalid → 400; these are the only user-fault errors).
2. `PricingService` reads the stored rate. Fresh (< 5 minutes old) → serve it
   with its `fetched_at`. **This is the path almost every request takes — one
   database read, no network.** (At 10,000 requests/day, at most 288 — under
   3% — can ever trigger a refresh, since one refresh renews all 36 rates for
   5 minutes.)
3. Stale or missing → `RateRefreshService.refresh_shared!`:
   - If another request's refresh is already running, wait and share its
     result — success or failure. Never fire a second call.
   - If refreshing is on hold (a recent refresh failed), fail immediately
     with `OnHoldError`. No upstream call.
   - Otherwise: fetch all 36 rates in ONE `rate-api` call (up to 3 tries,
     200ms apart, 2s limit each), save them, reset the hold. A failed refresh
     starts/doubles the hold.
4. Service re-reads the stored rate and serves it, or sets a clear error;
   the controller turns the error's class into 504 (timeout), 503 (knowingly
   unavailable: allowance spent / on hold / rate missing from a partial
   response), or 502 (upstream failed).

## Where to change what

- **Add a hotel/room/period:** the lists at the top of
  `RateRefreshService` — one edit; validation and fetching follow. (If the
  catalog ever gets huge, see "Known limit" under README design decision 1.)
- **Change the 5-minute validity:** `StoredRate::VALID_FOR`.
- **Change the per-call time limit:** env var `RATE_API_TIMEOUT_SECONDS`
  (default 2, set in `RateApiClient`).
- **Change retry counts/pauses/hold cap:** constants at the top of
  `RateRefreshService` (tier 1) and `RefreshState` (tier 2).
- **Handle a new upstream failure mode:** add an error class in
  `RateApiClient` (with `retryable?`), a sentence in
  `PricingService#message_for`, and a status in
  `PricingController::ERROR_STATUSES` if it isn't 502.
- **API URL/token:** env vars `RATE_API_URL`, `RATE_API_TOKEN`
  (see `docker-compose.yml`).

## Tests — where and how

- `test/lib/rate_api_client_test.rb` — one test per upstream failure mode;
  the timeout test runs a real never-answering TCP server.
- `test/models/` — freshness at the exact 299/300/301-second boundary
  (`stored_rate_test`), the doubling-hold arithmetic (`refresh_state_test`).
- `test/services/rate_refresh_service_test.rb` — batching, partial
  responses, retry behavior. Pauses are stubbed; tests never sleep.
- `test/services/rate_refresh_coordination_test.rb` — the race tests: many
  threads, a latch holding the leader mid-call, exactly one API call
  asserted. Runs with per-test transactions OFF (threads must see each
  other's writes) and manual cleanup.
- `test/controllers/pricing_controller_test.rb` — end-to-end: serve-fresh
  with zero API calls, stale-triggers-one-refresh, every error status.

Tests never contact the real `rate-api` (it fails on purpose at random —
tests would flake); its behavior is faked per test.

## What the scaffold provided vs. what this submission changed

For a reader who wants to review the *work* rather than the whole repo:

**Untouched from the scaffold:** the routes, `BaseService`, `ApplicationRecord`/
`ApplicationController`, `docker-compose.yml`, the Gemfile (no dependencies
added or removed), and the test setup (`test_helper.rb`).

**Modified:**
- `lib/rate_api_client.rb` — was a bare HTTP call with no time limit and no
  error checking; gained the 2-second timeout, the eight named error classes,
  batch fetching, and rate-to-text normalization. The old unchecked `get_rate`
  method was removed.
- `app/services/api/v1/pricing_service.rb` — was "call the API every time";
  rewritten to serve from stored rates and refresh only when stale.
- `app/controllers/api/v1/pricing_controller.rb` — kept its validation shape;
  its allowlists now reference one shared source, and it gained the
  per-failure status mapping (504/503/502) and `fetched_at` in the response.
- `Dockerfile` — one fix: remove a stale server pid file at startup so an
  unclean shutdown can't block the next boot.
- `test/controllers/pricing_controller_test.rb` — the scaffold's 7 tests all
  survive (adapted to the new flow, none deleted) plus the new end-to-end
  tests.
- `README.md` — the assignment text became the design document.

**Added from scratch:** everything else — `StoredRate` and `RefreshState` with
their migrations (the scaffold had no tables), `RateRefreshService`, the
coordination initializer, `EventLog`, all test files except the controller
one, and the three documents (`README` rewrite, this guide, `SOLUTION_FAQ`).

The git history tells the same story commit by commit — each one is a single
step with its reasoning in the message.

## Gotchas that will actually bite you

- **Run tests inside the container**, from this directory:
  `docker compose exec interview-dev ./bin/rails test` — the host Ruby is 2.6.
- **After adding/changing an initializer, restart the app container**
  (`docker compose restart interview-dev`) — dev live-reload covers `app/`
  only.
- **The real rate-api allows 1,000 calls/day** and then 429s everything;
  restart its container to reset while developing.
- The app assumes **one process** (what the provided setup runs): the
  coalescing lock is in-memory. Running several processes needs a shared
  lock (Redis) — see README design decision 3.
