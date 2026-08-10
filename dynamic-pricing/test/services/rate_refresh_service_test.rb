require "test_helper"

class RateRefreshServiceTest < ActiveSupport::TestCase
  def api_response_for(combinations, rate: "100")
    combinations.map do |c|
      { "period" => c[:period], "hotel" => c[:hotel], "room" => c[:room], "rate" => rate }
    end
  end

  test "asks for every combination exactly once, in one call" do
    assert_equal 36, RateRefreshService::ALL_COMBINATIONS.length
    assert_equal 36, RateRefreshService::ALL_COMBINATIONS.uniq.length

    calls = []
    fake_fetch = lambda do |attributes|
      calls << attributes
      api_response_for(attributes)
    end
    RateApiClient.stub(:fetch_rates, fake_fetch) do
      RateRefreshService.refresh!
    end
    assert_equal 1, calls.length, "expected exactly one rate API call"
    assert_equal 36, calls.first.length
  end

  test "stores all 36 rates with the fetch-send time" do
    freeze_time do
      RateApiClient.stub(:fetch_rates, api_response_for(RateRefreshService::ALL_COMBINATIONS)) do
        RateRefreshService.refresh!
      end
      assert_equal 36, StoredRate.count
      sample = StoredRate.find_rate(period: "Winter", hotel: "GitawayHotel", room: "RestfulKing")
      assert_equal "100", sample.rate
      assert_equal Time.current, sample.fetched_at
    end
  end

  test "updates existing rows in place instead of adding rows" do
    StoredRate.create!(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom",
                       rate: "1", fetched_at: 10.minutes.ago)
    RateApiClient.stub(:fetch_rates, api_response_for(RateRefreshService::ALL_COMBINATIONS, rate: "200")) do
      RateRefreshService.refresh!
    end
    assert_equal 36, StoredRate.count
    updated = StoredRate.find_rate(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
    assert_equal "200", updated.rate
    assert updated.fresh?
  end

  test "an incomplete response stores what came back but counts as a failure" do
    partial = api_response_for([{ period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }])
    RateApiClient.stub(:fetch_rates, partial) do
      assert_raises(RateRefreshService::IncompleteResponseError) { RateRefreshService.refresh! }
    end
    assert_equal 1, StoredRate.count, "the rate that did arrive is kept"
  end

  test "an incomplete response is not retried within the refresh" do
    calls = 0
    partial = lambda do |_attributes|
      calls += 1
      api_response_for([{ period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }])
    end
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, partial) do
        assert_raises(RateRefreshService::IncompleteResponseError) { RateRefreshService.refresh! }
      end
    end
    assert_equal 1, calls, "a well-formed but incomplete answer gives no reason to ask again 200ms later"
  end

  test "entries for combinations we never asked about are ignored" do
    response = api_response_for(RateRefreshService::ALL_COMBINATIONS) +
               [{ "period" => "Banana", "hotel" => "FloatingPointResort",
                  "room" => "SingletonRoom", "rate" => "999" }]
    RateApiClient.stub(:fetch_rates, response) do
      RateRefreshService.refresh!
    end
    assert_equal 36, StoredRate.count
    assert_nil StoredRate.find_by(period: "Banana")
  end

  test "a response with none of the requested combinations raises and stores nothing" do
    junk = [{ "period" => "Banana", "hotel" => "X", "room" => "Y", "rate" => "1" }]
    RateApiClient.stub(:fetch_rates, junk) do
      assert_raises(RateApiClient::MalformedResponseError) { RateRefreshService.refresh! }
    end
    assert_equal 0, StoredRate.count
  end

  test "a rate API failure propagates and stores nothing" do
    raise_error = proc { raise RateApiClient::IntermittentError, "intermittent issue" }
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, raise_error) do
        assert_raises(RateApiClient::IntermittentError) { RateRefreshService.refresh! }
      end
    end
    assert_equal 0, StoredRate.count
  end

  # -- Retry tier 1: up to 3 tries with a fixed 200ms pause --

  test "a transient failure is retried and the refresh then succeeds" do
    calls = 0
    flaky = lambda do |attributes|
      calls += 1
      raise RateApiClient::IntermittentError, "intermittent issue" if calls < 3
      api_response_for(attributes)
    end
    pauses = []
    record_pause = ->(seconds) { pauses << seconds }
    RateRefreshService.stub(:pause, record_pause) do
      RateApiClient.stub(:fetch_rates, flaky) do
        RateRefreshService.refresh!
      end
    end
    assert_equal 3, calls
    assert_equal [0.2, 0.2], pauses, "a fixed 200ms pause between tries"
    assert_equal 36, StoredRate.count
  end

  test "gives up after 3 tries when every try fails" do
    calls = 0
    always_failing = proc { calls += 1; raise RateApiClient::ServerError, "HTTP 500" }
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, always_failing) do
        assert_raises(RateApiClient::ServerError) { RateRefreshService.refresh! }
      end
    end
    assert_equal 3, calls
    assert_equal 0, StoredRate.count
  end

  test "an error that a retry cannot fix is not retried" do
    calls = 0
    quota_spent = proc { calls += 1; raise RateApiClient::QuotaExhaustedError, "HTTP 429" }
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, quota_spent) do
        assert_raises(RateApiClient::QuotaExhaustedError) { RateRefreshService.refresh! }
      end
    end
    assert_equal 1, calls, "a spent daily allowance must not be retried"
  end

  # -- The structured log events operators depend on --

  def capturing_logs
    captured = StringIO.new
    original_logger = Rails.logger
    Rails.logger = Logger.new(captured)
    yield
    captured.string
  ensure
    Rails.logger = original_logger
  end

  test "a successful refresh logs the API call and the outcome" do
    logs = capturing_logs do
      RateApiClient.stub(:fetch_rates, api_response_for(RateRefreshService::ALL_COMBINATIONS)) do
        RateRefreshService.refresh!
      end
    end
    assert_match(/event=rate_api_call try=1 duration_ms=\d+ outcome=ok/, logs)
    assert_includes logs, "event=refresh_succeeded stored=36 tries=1"
  end

  test "a failed refresh logs each try and the final failure" do
    always_failing = proc { raise RateApiClient::ServerError, "HTTP 500" }
    logs = capturing_logs do
      RateRefreshService.stub(:pause, nil) do
        RateApiClient.stub(:fetch_rates, always_failing) do
          assert_raises(RateApiClient::ServerError) { RateRefreshService.refresh! }
        end
      end
    end
    assert_includes logs, "outcome=RateApiClient::ServerError"
    assert_includes logs, "event=refresh_failed error=RateApiClient::ServerError tries=3"
  end

  test "the stored fetch time belongs to the try that succeeded, not the first try" do
    freeze_time do
      calls = 0
      flaky = lambda do |attributes|
        calls += 1
        if calls == 1
          travel 2.seconds # time passes during the failed first try
          raise RateApiClient::TimeoutError, "stalled"
        end
        api_response_for(attributes)
      end
      RateRefreshService.stub(:pause, nil) do
        RateApiClient.stub(:fetch_rates, flaky) do
          RateRefreshService.refresh!
        end
      end
      sample = StoredRate.find_rate(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
      assert_equal Time.current, sample.fetched_at,
                   "fetched_at must be re-stamped for the successful try"
    end
  end
end
