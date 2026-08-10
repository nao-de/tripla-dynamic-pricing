# Refreshes the stored rates by asking the rate API for ALL 36 combinations
# in one request. One batched call costs the same single unit of the 1,000/day
# allowance as a one-combination call — this is the central trick that lets
# 10,000+ user requests a day cost at most ~288 upstream calls.
#
# Fetch-everything assumes the catalog stays small enough for one call; if it
# grew into the thousands, refresh by catalog group instead (see "Known limit"
# under design decision 1 in the README).
#
# Contract on failure: raises the RateApiClient error untouched; nothing is
# stored. Contract on an INCOMPLETE response: entries the API did return are
# stored (their users get fresh rates), but the round counts as failed —
# IncompleteResponseError — so the doubling pause paces further attempts;
# combinations it omitted stay stale until then. Entries for combinations we
# never asked about are ignored, so the table can only ever hold the 36 real
# combinations.
#
# Deliberately NOT a BaseService (run/valid?/errors) service like the others:
# failure here is communicated by raising, because the coalescing entry point
# below must hand the leader's exact exception to every waiting request —
# something an errors-array contract cannot express. The BaseService-style
# PricingService is the boundary that converts these exceptions into messages.
class RateRefreshService
  PERIODS = %w[Summer Autumn Winter Spring].freeze
  HOTELS  = %w[FloatingPointResort GitawayHotel RecursionRetreat].freeze
  ROOMS   = %w[SingletonRoom BooleanTwin RestfulKing].freeze

  ALL_COMBINATIONS = PERIODS.product(HOTELS, ROOMS).map do |period, hotel, room|
    { period: period, hotel: hotel, room: room }
  end.freeze

  # Retry tier 1: one refresh makes up to 3 tries with a fixed 200ms pause
  # between them. Short, because a user request is synchronously waiting, and
  # the API's transient failures fail in milliseconds. (A doubling pause was
  # considered and dropped: with only two pauses it buys ~100ms in a corner
  # case — not worth the extra concept.) Errors whose retryable? is false
  # (bad token, invalid request, spent allowance) raise immediately — an
  # identical retry cannot help.
  MAX_TRIES = 3
  PAUSE_SECONDS = 0.2

  # Raised when the rate API answered but left out combinations we asked for.
  # The rates it DID return are already stored by then — real data is kept —
  # but the round counts as failed, so the doubling pause gates the next
  # attempt. Without that, every request for a persistently-missing rate
  # could trigger its own refresh and burn the daily allowance. Deliberately
  # NOT retried within the refresh: the answer was well-formed, so there is
  # no evidence an immediate retry would come back any more complete.
  class IncompleteResponseError < StandardError; end

  # Raised instead of calling the rate API while refreshing is on hold after
  # a failed refresh. Carries what failed and when trying again is allowed,
  # so the web layer can tell the user something specific.
  class OnHoldError < StandardError
    attr_reader :cause_class, :cause_message, :retry_at

    def initialize(state)
      @cause_class = state.last_error_class
      @cause_message = state.last_error_message
      @retry_at = state.next_attempt_allowed_at
      seconds_left = (retry_at - Time.current).ceil
      super("rate refreshes are on hold for another #{seconds_left}s " \
            "after a failed refresh (#{cause_class}: #{cause_message})")
    end
  end

  # The entry point request handlers use. Guarantees that simultaneous callers
  # produce exactly ONE rate API refresh: the first caller in (the leader) runs
  # refresh!; everyone who was already waiting when it finished consumes the
  # leader's outcome — its success, or its error — instead of firing their own.
  # Callers arriving AFTER a round completed start a fresh round (whether one
  # is needed at all is the caller's staleness check, made before calling this).
  #
  # Retry tier 2 lives here too: while a hold from a failed refresh is active,
  # callers get an immediate OnHoldError at zero upstream cost.
  def self.refresh_shared!
    coordination = Rails.application.config.x.rate_refresh_coordination
    rounds_before_waiting = coordination[:completed_rounds]
    coordination[:lock].synchronize do
      if coordination[:completed_rounds] == rounds_before_waiting
        # No round finished while we waited for the lock: we are the leader.
        state = RefreshState.current
        if state.on_hold?
          EventLog.info(:refresh_refused_on_hold,
                        seconds_left: (state.next_attempt_allowed_at - Time.current).ceil)
          raise OnHoldError.new(state)
        end

        begin
          fetched_at = refresh!
          # The outcome is published BEFORE any bookkeeping, in both branches:
          # what waiters consume must always be THIS round's true result, even
          # if a status write fails at the worst moment. Bookkeeping failures
          # are logged, never allowed to replace or mask the outcome.
          coordination[:outcome] = { value: fetched_at }
          record_quietly { state.record_success! }
          fetched_at
        rescue StandardError => e
          coordination[:outcome] = { error: e }
          record_quietly do
            state.record_failure!(e)
            EventLog.warn(:refresh_hold_started,
                          wait_seconds: RefreshState.wait_seconds_after(state.consecutive_failures),
                          consecutive_failures: state.consecutive_failures,
                          error: e.class.name)
          end
          raise
        ensure
          coordination[:completed_rounds] += 1
        end
      else
        # A round finished while we waited: consume the leader's outcome.
        # Retrying ourselves here would defeat the point of waiting — the
        # leader just asked the rate API, three times, milliseconds ago.
        outcome = coordination[:outcome]
        raise outcome[:error] if outcome[:error]
        outcome[:value]
      end
    end
  end

  def self.refresh!
    tries = 0
    begin
      tries += 1
      # Stamped BEFORE this try is sent: a rate's recorded age can then only
      # ever overestimate its real age — the safe side of the 5-minute rule.
      # A retry re-stamps, so the stamp always belongs to the try that succeeded.
      fetched_at = Time.current
      rates = timed_fetch(tries)
      rows = storable_rows(rates, fetched_at)
      if rows.empty?
        raise RateApiClient::MalformedResponseError,
              "rate API response contained none of the requested combinations"
      end
      StoredRate.upsert_all(rows, unique_by: %i[period hotel room], record_timestamps: true)
      if rows.length < ALL_COMBINATIONS.length
        EventLog.warn(:refresh_incomplete, stored: rows.length,
                      missing: ALL_COMBINATIONS.length - rows.length, tries: tries)
        raise IncompleteResponseError,
              "rate API returned only #{rows.length} of #{ALL_COMBINATIONS.length} requested rates"
      end
      EventLog.info(:refresh_succeeded, stored: rows.length, tries: tries)
      fetched_at
    rescue RateApiClient::Error => e
      if e.retryable? && tries < MAX_TRIES
        pause(PAUSE_SECONDS)
        retry
      end
      EventLog.warn(:refresh_failed, error: e.class.name, tries: tries)
      raise
    end
  end

  class << self
    private

    # Separate method so tests can observe pauses without really sleeping.
    def pause(seconds)
      sleep(seconds)
    end

    # Bookkeeping (the hold-status row, its log line) must never change what a
    # round reports: a failed status write is logged and swallowed, so the
    # refresh outcome — already published — stands untouched.
    def record_quietly
      yield
    rescue StandardError => e
      EventLog.warn(:refresh_bookkeeping_failed, error: e.class.name)
    end

    # One rate API call, with its duration and outcome logged whether it
    # answered or failed — the raw material for watching allowance usage
    # and error rates in production.
    def timed_fetch(try_number)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      rates = RateApiClient.fetch_rates(ALL_COMBINATIONS)
      EventLog.info(:rate_api_call, try: try_number, duration_ms: elapsed_ms(started), outcome: :ok)
      rates
    rescue RateApiClient::Error => e
      EventLog.warn(:rate_api_call, try: try_number, duration_ms: elapsed_ms(started), outcome: e.class.name)
      raise
    end

    def elapsed_ms(started)
      ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    end

    def storable_rows(rates, fetched_at)
      known = ALL_COMBINATIONS.to_set { |c| [c[:period], c[:hotel], c[:room]] }
      rates.filter_map do |entry|
        key = [entry["period"], entry["hotel"], entry["room"]]
        next unless known.include?(key)

        { period: entry["period"], hotel: entry["hotel"], room: entry["room"],
          rate: entry["rate"], fetched_at: fetched_at }
      end
    end
  end
end
