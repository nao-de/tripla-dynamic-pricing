require "test_helper"
require "socket"

class RateApiClientTest < ActiveSupport::TestCase
  test "limits each call to 2 seconds by default" do
    assert_equal 2.0, RateApiClient.default_options[:timeout]
  end

  test "gives up quickly when the rate API stalls instead of hanging" do
    # A real TCP server that accepts the connection but never answers —
    # the same behavior as the rate API's observed 120-second stalls.
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    original_base_uri = RateApiClient.base_uri
    RateApiClient.base_uri "http://127.0.0.1:#{port}"

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_raises(Net::ReadTimeout) do
      RateApiClient.get_rate(period: "Summer", hotel: "GitawayHotel", room: "BooleanTwin")
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert elapsed < 5, "expected to give up in ~2s, took #{elapsed.round(1)}s"
  ensure
    RateApiClient.base_uri original_base_uri
    server&.close
  end
end
