class RateApiClient
  include HTTParty
  base_uri ENV.fetch('RATE_API_URL', 'http://localhost:8080')
  headers "Content-Type" => "application/json"
  headers 'token' => ENV.fetch('RATE_API_TOKEN', '04aa6f42aa03f220c2ae9a276cd68c62')

  # The rate API sometimes stalls (observed hanging 120 seconds); healthy calls
  # answer in under 30ms, so 2 seconds is a wide margin. Applies separately to
  # connecting and to reading the response.
  default_timeout ENV.fetch('RATE_API_TIMEOUT_SECONDS', '2').to_f

  # One named error per observed way the rate API fails, so callers can react
  # to each specifically instead of pattern-matching strings. `retryable?`
  # answers "could an identical call succeed if tried again in a moment?"
  class Error < StandardError
    def retryable? = false
  end

  # -- Transient failures: an identical retry may succeed --
  class TimeoutError < Error          # no answer within the time limit (the stalls)
    def retryable? = true
  end
  class ConnectionFailedError < Error # could not reach the rate API at all
    def retryable? = true
  end
  class ServerError < Error           # HTTP 5xx
    def retryable? = true
  end
  class IntermittentError < Error     # HTTP 200 but the body says "status": "error"
    def retryable? = true
  end
  class MalformedResponseError < Error # body is not JSON, or has no rates list
    def retryable? = true
  end

  # -- Permanent failures: retrying an identical call cannot help --
  class QuotaExhaustedError < Error; end # HTTP 429: the 1,000/day allowance is spent
  class AuthError < Error; end           # HTTP 401: token rejected
  class InvalidRequestError < Error; end # HTTP 400: the API refused our attributes

  # Fetches rates for the given attribute combinations in ONE request
  # (the API batches: a 36-combination request costs the same single unit of
  # the daily allowance as a 1-combination request).
  #
  # Returns the parsed list of rate hashes ({"period", "hotel", "room", "rate"}),
  # or raises one of the named errors above. Never returns a half-checked
  # response: if this method returns, the body was valid.
  def self.fetch_rates(attributes)
    response = post("/pricing", body: { attributes: attributes }.to_json)
    ensure_accepted!(response)
    parse_rates!(response.body)
  rescue Net::OpenTimeout, Net::ReadTimeout
    raise TimeoutError, "rate API gave no answer within #{default_options[:timeout]}s"
  rescue Errno::ECONNREFUSED, Errno::EHOSTUNREACH, SocketError => e
    raise ConnectionFailedError, "could not connect to the rate API: #{e.message}"
  end

  # Deprecated original entry point; still used by PricingService until the
  # cache-backed flow replaces it. Returns the raw HTTP response unchecked.
  def self.get_rate(period:, hotel:, room:)
    params = {
      attributes: [
        {
          period: period,
          hotel: hotel,
          room: room
        }
      ]
    }.to_json
    self.post("/pricing", body: params)
  end

  class << self
    private

    def ensure_accepted!(response)
      case response.code
      when 200 then nil
      when 400 then raise InvalidRequestError, "rate API refused the request (HTTP 400): #{response.body}"
      when 401 then raise AuthError, "rate API rejected our token (HTTP 401)"
      when 429 then raise QuotaExhaustedError, "the daily allowance of rate API calls is spent (HTTP 429)"
      else raise ServerError, "rate API failed (HTTP #{response.code})"
      end
    end

    def parse_rates!(body)
      parsed = JSON.parse(body.to_s)
      # The API sometimes reports failure INSIDE a successful HTTP response —
      # "status": "error" with a message — so the HTTP code alone can't be trusted.
      if parsed.is_a?(Hash) && parsed["status"] == "error"
        raise IntermittentError, "rate API reported an error: #{parsed['message'] || 'no message given'}"
      end
      rates = parsed.is_a?(Hash) ? parsed["rates"] : nil
      unless rates.is_a?(Array)
        raise MalformedResponseError, "rate API response has no rates list"
      end
      normalize(rates)
    rescue JSON::ParserError
      raise MalformedResponseError, "rate API response is not valid JSON"
    end

    # The API returns the rate value inconsistently — sometimes a number
    # (55200), sometimes text ("55600"). Callers always get text. A missing
    # rate value is refused rather than silently becoming an empty string.
    def normalize(rates)
      rates.map do |entry|
        unless entry.is_a?(Hash) && !entry["rate"].nil?
          raise MalformedResponseError, "a rates entry has no rate value: #{entry.inspect}"
        end
        entry.merge("rate" => entry["rate"].to_s)
      end
    end
  end
end
