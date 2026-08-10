require "test_helper"
require "socket"

class RateApiClientTest < ActiveSupport::TestCase
  ATTRIBUTES = [{ period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }].freeze

  def http_response(code:, body:)
    OpenStruct.new(code: code, body: body)
  end

  test "fetch_rates returns the parsed rates list on success" do
    body = { "rates" => [{ "period" => "Summer", "hotel" => "FloatingPointResort",
                           "room" => "SingletonRoom", "rate" => "15000" }] }.to_json
    RateApiClient.stub(:post, http_response(code: 200, body: body)) do
      rates = RateApiClient.fetch_rates(ATTRIBUTES)
      assert_equal 1, rates.length
      assert_equal "15000", rates.first["rate"]
    end
  end

  test "a numeric rate is returned as text" do
    body = { "rates" => [{ "period" => "Summer", "hotel" => "FloatingPointResort",
                           "room" => "SingletonRoom", "rate" => 55200 }] }.to_json
    RateApiClient.stub(:post, http_response(code: 200, body: body)) do
      assert_equal "55200", RateApiClient.fetch_rates(ATTRIBUTES).first["rate"]
    end
  end

  test "a text rate stays text" do
    body = { "rates" => [{ "period" => "Summer", "hotel" => "FloatingPointResort",
                           "room" => "SingletonRoom", "rate" => "55600" }] }.to_json
    RateApiClient.stub(:post, http_response(code: 200, body: body)) do
      assert_equal "55600", RateApiClient.fetch_rates(ATTRIBUTES).first["rate"]
    end
  end

  test "a rates entry with no rate value raises MalformedResponseError" do
    body = { "rates" => [{ "period" => "Summer", "hotel" => "FloatingPointResort",
                           "room" => "SingletonRoom" }] }.to_json
    RateApiClient.stub(:post, http_response(code: 200, body: body)) do
      assert_raises(RateApiClient::MalformedResponseError) { RateApiClient.fetch_rates(ATTRIBUTES) }
    end
  end

  test "an HTTP 200 whose body reports an error raises IntermittentError (retryable)" do
    body = { "status" => "error", "message" => "Failed to process rates due to an intermittent issue." }.to_json
    RateApiClient.stub(:post, http_response(code: 200, body: body)) do
      error = assert_raises(RateApiClient::IntermittentError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      assert_includes error.message, "intermittent issue"
      assert error.retryable?
    end
  end

  test "an HTTP 500 raises ServerError (retryable)" do
    RateApiClient.stub(:post, http_response(code: 500, body: '{"error":"An unexpected internal error occurred"}')) do
      error = assert_raises(RateApiClient::ServerError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      assert error.retryable?
    end
  end

  test "a body that is not JSON raises MalformedResponseError (retryable)" do
    RateApiClient.stub(:post, http_response(code: 200, body: "<html>gateway error</html>")) do
      error = assert_raises(RateApiClient::MalformedResponseError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      assert error.retryable?
    end
  end

  test "a JSON body with no rates list raises MalformedResponseError" do
    RateApiClient.stub(:post, http_response(code: 200, body: '{"unexpected":"shape"}')) do
      assert_raises(RateApiClient::MalformedResponseError) { RateApiClient.fetch_rates(ATTRIBUTES) }
    end
  end

  test "an HTTP 429 raises QuotaExhaustedError (not retryable)" do
    RateApiClient.stub(:post, http_response(code: 429, body: '{"error":"Rate limit exceeded (1000/day)"}')) do
      error = assert_raises(RateApiClient::QuotaExhaustedError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      refute error.retryable?
    end
  end

  test "an HTTP 401 raises AuthError (not retryable)" do
    RateApiClient.stub(:post, http_response(code: 401, body: '{"error":"Unauthorized"}')) do
      error = assert_raises(RateApiClient::AuthError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      refute error.retryable?
    end
  end

  test "an HTTP 400 raises InvalidRequestError (not retryable)" do
    RateApiClient.stub(:post, http_response(code: 400, body: '{"error":"Invalid attribute"}')) do
      error = assert_raises(RateApiClient::InvalidRequestError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      refute error.retryable?
    end
  end

  test "a timed-out call raises TimeoutError (retryable)" do
    raise_timeout = proc { raise Net::ReadTimeout }
    RateApiClient.stub(:post, raise_timeout) do
      error = assert_raises(RateApiClient::TimeoutError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      assert error.retryable?
    end
  end

  test "an unreachable rate API raises ConnectionFailedError (retryable)" do
    raise_refused = proc { raise Errno::ECONNREFUSED }
    RateApiClient.stub(:post, raise_refused) do
      error = assert_raises(RateApiClient::ConnectionFailedError) { RateApiClient.fetch_rates(ATTRIBUTES) }
      assert error.retryable?
    end
  end

  test "a connection that dies mid-exchange raises ConnectionFailedError (retryable)" do
    [Errno::ECONNRESET, Errno::EPIPE, EOFError].each do |exception_class|
      raise_it = proc { raise exception_class }
      RateApiClient.stub(:post, raise_it) do
        error = assert_raises(RateApiClient::ConnectionFailedError, exception_class.name) do
          RateApiClient.fetch_rates(ATTRIBUTES)
        end
        assert error.retryable?, "#{exception_class} must be retryable"
      end
    end
  end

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
    assert_raises(RateApiClient::TimeoutError) do
      RateApiClient.fetch_rates([{ period: "Summer", hotel: "GitawayHotel", room: "BooleanTwin" }])
    end
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert elapsed < 5, "expected to give up in ~2s, took #{elapsed.round(1)}s"
  ensure
    RateApiClient.base_uri original_base_uri
    server&.close
  end
end
