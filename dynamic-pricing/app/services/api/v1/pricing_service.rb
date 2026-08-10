module Api::V1
  # Serves one rate. The fast path — by far the common one — is a single
  # database read of a still-fresh stored rate: no rate API call at all.
  # Only when the stored rate is missing or older than 5 minutes does this
  # trigger a refresh (of all 36 rates, shared with any simultaneous
  # requests), then serves from what the refresh stored.
  class PricingService < BaseService
    # When the served rate was fetched from the pricing model. Freshness is
    # guaranteed at the moment WE serve; transit time to the user is outside
    # any server's control, so this lets consumers judge a rate's age
    # themselves (decided in plan review round 2 — no freshness buffer).
    attr_reader :fetched_at

    # The error that stopped us serving a fresh rate, if any — the controller
    # turns its class into the HTTP status (502/503/504).
    attr_reader :refresh_error

    def initialize(period:, hotel:, room:)
      @period = period
      @hotel = hotel
      @room = room
    end

    def run
      stored = find_stored_rate
      if stored&.fresh?
        serve(stored)
        log_lookup(:served_fresh)
        return
      end

      begin
        RateRefreshService.refresh_shared!
      rescue StandardError => e
        # The refresh failed (or is on hold after a recent failure). But an
        # incomplete response still stores the rates it DID contain — so
        # re-check before erroring: if this rate arrived, serve it.
        stored = find_stored_rate
        if stored&.fresh?
          serve(stored)
          log_lookup(:served_after_refresh)
          return
        end
        # No fresh rate obtainable. Per the design: never serve a rate older
        # than 5 minutes — a clear, per-error message instead, with the error
        # kept for the controller to pick the right HTTP status.
        @refresh_error = e
        errors << message_for(e)
        log_lookup(:refresh_failed, error: e.class.name)
        return
      end

      stored = find_stored_rate
      if stored&.fresh?
        serve(stored)
        log_lookup(:served_after_refresh)
      else
        # Defensive net: a fully successful refresh stores every combination,
        # so this should be unreachable — but serving code must never crash
        # on a surprise, so the honest error stays.
        errors << "No fresh rate is available for this room right now. Please try again shortly."
        log_lookup(:no_fresh_rate)
      end
    end

    private

    # One user-facing sentence per way the refresh can fail. No internals
    # leaked; each says what happened and what the user can do.
    def message_for(error)
      case error
      when RateApiClient::TimeoutError
        "The pricing service took too long to answer. Please try again shortly."
      when RateApiClient::ConnectionFailedError
        "The pricing service could not be reached. Please try again shortly."
      when RateApiClient::QuotaExhaustedError
        "The daily allowance of pricing lookups is used up. Fresh rates resume when it resets — please try again later."
      when RateRefreshService::IncompleteResponseError
        "The pricing service left this room's rate out of its answer. Please try again shortly."
      when RateRefreshService::OnHoldError
        "Rate lookups are paused for a moment after repeated pricing-service failures. Please try again shortly."
      when RateApiClient::AuthError, RateApiClient::InvalidRequestError
        "The pricing service rejected our request — a configuration problem on our side, not yours. Please try again later."
      else
        "The pricing service failed while calculating rates. Please try again shortly."
      end
    end

    def serve(stored)
      @result = stored.rate
      @fetched_at = stored.fetched_at
    end

    def find_stored_rate
      StoredRate.find_rate(period: @period, hotel: @hotel, room: @room)
    end

    def log_lookup(outcome, **extra)
      EventLog.info(:rate_lookup, period: @period, hotel: @hotel, room: @room,
                                  outcome: outcome, **extra)
    end
  end
end
