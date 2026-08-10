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
# stored. Contract on partial success: entries the API did return are stored,
# combinations it omitted simply stay stale (and will trigger another refresh);
# entries for combinations we never asked about are ignored, so the table can
# only ever hold the 36 real combinations.
class RateRefreshService
  PERIODS = %w[Summer Autumn Winter Spring].freeze
  HOTELS  = %w[FloatingPointResort GitawayHotel RecursionRetreat].freeze
  ROOMS   = %w[SingletonRoom BooleanTwin RestfulKing].freeze

  ALL_COMBINATIONS = PERIODS.product(HOTELS, ROOMS).map do |period, hotel, room|
    { period: period, hotel: hotel, room: room }
  end.freeze

  def self.refresh!
    # Stamped BEFORE the request is sent: a rate's recorded age can then only
    # ever overestimate its real age — the safe side of the 5-minute rule.
    fetched_at = Time.current
    rates = RateApiClient.fetch_rates(ALL_COMBINATIONS)
    rows = storable_rows(rates, fetched_at)
    if rows.empty?
      raise RateApiClient::MalformedResponseError,
            "rate API response contained none of the requested combinations"
    end
    StoredRate.upsert_all(rows, unique_by: %i[period hotel room], record_timestamps: true)
    fetched_at
  end

  class << self
    private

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
