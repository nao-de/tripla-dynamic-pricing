# In-memory coordination state for rate refreshes: the lock that guarantees
# only one refresh runs at a time, plus the finished round's outcome so that
# requests which waited on an in-flight refresh consume ITS result instead of
# firing their own (see design decision 7 in the README).
#
# Defined in an initializer on purpose: constants and class-level state in
# app/ are reloaded in development on every code change, which would silently
# replace the lock mid-flight. Initializers run once per process.
#
# NOTE: memory is per-process, so this guarantee holds within ONE app process —
# exactly what the provided Docker setup runs (see design decision 3's honest
# limit; multiple processes would need a shared lock, e.g. Redis).
Rails.application.config.x.rate_refresh_coordination = {
  lock: Mutex.new,
  # Counts completed refresh rounds. A thread that wanted a refresh before
  # round N finished, but acquired the lock after, sees the counter moved and
  # knows a refresh just happened while it waited.
  completed_rounds: 0,
  # The last round's outcome: { value: fetched_at } or { error: exception }.
  outcome: nil
}
