class RateApiClient
  include HTTParty
  base_uri ENV.fetch('RATE_API_URL', 'http://localhost:8080')
  headers "Content-Type" => "application/json"
  headers 'token' => ENV.fetch('RATE_API_TOKEN', '04aa6f42aa03f220c2ae9a276cd68c62')

  # The rate API sometimes stalls (observed hanging 120 seconds); healthy calls
  # answer in under 30ms, so 2 seconds is a wide margin. Applies separately to
  # connecting and to reading the response.
  default_timeout ENV.fetch('RATE_API_TIMEOUT_SECONDS', '2').to_f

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
end
