module Api::V1
  # Serves one rate. The fast path — by far the common one — is a single
  # database read of a still-fresh stored rate: no rate API call at all.
  # Only when the stored rate is missing or older than 5 minutes does this
  # trigger a refresh (of all 36 rates, shared with any simultaneous
  # requests), then serves from what the refresh stored.
  class PricingService < BaseService
    def initialize(period:, hotel:, room:)
      @period = period
      @hotel = hotel
      @room = room
    end

    def run
      stored = find_stored_rate
      if stored&.fresh?
        @result = stored.rate
        return
      end

      begin
        RateRefreshService.refresh_shared!
      rescue StandardError
        # The refresh failed (or is on hold after a recent failure). Per the
        # design: never serve a rate older than 5 minutes — a clear error
        # instead. Specific per-error messages and statuses come from the
        # error mapping; this is the safety net that guarantees no crash.
        errors << "The pricing service is temporarily unavailable. Please try again shortly."
        return
      end

      stored = find_stored_rate
      if stored&.fresh?
        @result = stored.rate
      else
        # The refresh succeeded but this combination wasn't in the response
        # (the API may answer partially). Its stored rate is still stale.
        errors << "No fresh rate is available for this room right now. Please try again shortly."
      end
    end

    private

    def find_stored_rate
      StoredRate.find_rate(period: @period, hotel: @hotel, room: @room)
    end
  end
end
