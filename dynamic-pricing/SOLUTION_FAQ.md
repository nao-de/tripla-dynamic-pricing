# Solution FAQ

The questions a reviewer of this submission is most likely to ask, answered
directly. It complements the [README](README.md) (the design and its
reasoning) and the [CODEBASE_GUIDE](CODEBASE_GUIDE.md) (the map of the code) —
this is the conversation layer: ask me anything, starting with these.

---

**1. "Walk me through your approach."**

The assignment looks impossible at first: users ask 10,000 times a day, the
pricing API allows 1,000 calls a day, and every price has to be under 5 minutes
old. Two facts unlock it: there are only 36 possible price combinations, and
the API answers all 36 in a single call. So I keep all 36 saved in the
database with timestamps, serve everyone from that copy, and only when it goes
stale does one request make one call to re-fetch everything. Worst case that's
one call per 5-minute window — under 300 a day. Everything else in the project
is defense against the API being deliberately unreliable.

**2. "Why fetch all 36 at once instead of just the one being asked for?"**

Because a batch call costs the same one unit of budget as a single-rate call —
I verified that against the live API. Fetching one at a time can cost up to 36
calls per window, which blows the budget ten times over. Fetching everything
caps it at one. It's the single most important decision in the project; if the
catalog were huge this would stop making sense, and the README sketches
fetching by group as the next step.

**3. "Why SQLite instead of Redis or an in-memory cache?"**

It's 36 rows — Redis would be a whole new service for something the existing
database handles trivially. And memory has a real failure mode here: every
restart wipes it, and every wipe burns an API call to re-fetch. The database
survives restarts and is easy to test. Redis becomes the right answer the day
this runs as more than one process, and the README says exactly that.

**4. "What happens when a bunch of requests hit stale rates at the same time?"**

Exactly one of them makes the API call. The first one in takes a lock and does
the refresh; everyone else waits for it and uses its result — including its
failure. That last part matters: if waiters retried one by one, a hundred
requests would mean three hundred API calls in single file, which is the exact
problem the lock exists to prevent. There's a test that proves it: threads
held at a gate, released together, exactly one call counted — and I verified
the test fails if you delete the lock.

**5. "What does a user see when the pricing API is down?"**

An honest error, fast — never a stale price and never a hang. Specific status
and message per failure: 504 if the API timed out, 503 if we know rates are
unavailable for a bit (budget spent, or retries paused), 502 if it broke some
other way. After a failed refresh there's a doubling pause — 1 second, 2, 4,
up to 5 minutes — so a dead API can't eat the budget: even a full-day outage
costs about 885 of the 1,000 calls. Meanwhile any rates that are still fresh
keep being served normally.

**6. "The API fails in strange ways. How did you find them?"**

I probed the real container before designing anything — about 1,100 test
calls. It stalls (one hung a full two minutes), it returns HTTP 200 with an
error hidden inside the body, it throws random 500s, and it flips the price
between a number and a string. Each of those became a named error class with
its own test, and the 200-with-an-error-inside one is the trap the original
scaffold actually fell for — it checked the status code, trusted it, and
crashed.

**7. "Talk me through the retry numbers."**

Two layers. Inside one refresh: three tries, 200 milliseconds apart, each with
a 2-second limit — healthy calls answer in under 30ms, so 2 seconds is a huge
margin, and anything slower is one of the two-minute stalls nobody should wait
on. Between failed refreshes: the doubling pause, 1 second up to 5 minutes.
The 5-minute cap is the budget's protection — it means even nonstop failure
can't spend more than ~885 calls a day. All of them are constants with the
reasoning written next to them, and the logs record every call's duration so
production data could revise them.

**8. "Why not a background job that refreshes every 5 minutes?"**

It was a close call and the README says so. On-demand won because it needs no
job infrastructure — the scaffold has none — and it makes zero calls when
there's no traffic. The cost is that one user per window waits for the
refresh, usually milliseconds. If a hard latency guarantee ever appeared, the
scheduled version is the natural next step.

**9. "How do you guarantee the 5-minute rule?"**

The clock starts when the fetch is *sent*, not when the answer arrives — so
the recorded age can only ever overstate the true age, never understate it. A
rate is stale the moment it hits exactly 300 seconds, and there are tests at
299, 300, and 301. If a fresh rate can't be had, the user gets an error — the
code never falls back to a stale one, and there's a test proving that too.

**10. "What are the weaknesses? What would you fix first?"**

First, I'd make it safe for multiple processes. The design assumes one app
process: the refresh lock lives in that process's memory, so running several
copies would quietly break the one-refresh-at-a-time guarantee — each copy
would refresh on its own. (The stored rates themselves are fine across
processes; they're in the database. It's only the coordination that isn't.)
That's fine for the provided setup, which runs one process, but it's the first
thing I'd change for a real deployment: move the lock and the rates to Redis.
Second: the test suite fakes the HTTP client, so the exact wire format — the
request body, the token header — is verified by hand rather than by a test; a
small local-server test would close that.

**11. "How does this scale?"**

More traffic is easy: requests are one database read, and the refresh path
doesn't grow with traffic at all — a million requests a day still costs under
300 API calls. The first real ceiling is the single process, and the fix is
Redis for the rates and the lock, then horizontal scaling. More *hotels* is
the harder direction: the whole design assumes the catalog fits in one call.
At thousands of combinations I'd fetch by group — the budget sustains about
three group-refreshes per window — and past that the constraint itself has to
change, like the pricing model pushing updates to us.

**12. "How did you use AI, and what did you actually do?"**

It's disclosed in the README. Claude Code wrote the implementation commits and
probed the API; I held the design authority — twelve recorded review rounds
that changed real things. I specified the coalescing semantics (waiters
consume the in-flight refresh's result, never retry in turn), asked the
question that exposed the original outage design's unbounded spending, killed
a jitter mechanism and a self-imposed call counter after making each justify
what it actually prevented, and picked the final incomplete-response fix from
weighed alternatives — rejecting one that would have tripled the healthy-day
call cost. The work ran on a custom LLM harness I use — plan first, then
commit-by-commit execution where each diff stops for my review before landing,
then validation from a clean clone — so every commit's diff was reviewed before
it landed, and I can walk through any line of it — happily including the
refresh coordination and the quota arithmetic, which are the parts worth
grilling.

---

## Deeper cuts

Three technical questions for readers who want to go further:

- **"What if the API keeps returning 35 of 36 rates?"** Found this myself in a
  review pass after validation: it used to count as success, so every request
  for the missing rate could trigger its own refresh — unbounded spending. Now
  an incomplete answer keeps the rates it returned but counts as a failed
  round, so the pause paces attempts. There's a regression test: three
  requests for the missing rate, exactly one API call.
- **"Why is the round counter incremented in an `ensure` block?"** Because a
  *failed* refresh must still count as a completed round — otherwise the
  requests that were waiting on it wouldn't recognize a round happened,
  would each become leader in turn, and would re-fire the exact duplicate
  calls the lock prevents.
- **"Your 2-second timeout — what is it actually limiting?"** Time to connect
  and time waiting for a response, each. It's calibrated from measurements:
  healthy calls answer in under 30ms, failures either die instantly or stall
  for minutes — there's nothing in between worth waiting for. It's an env
  var, and the logs record real durations to revise it.
