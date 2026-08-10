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

  test "a partial response stores what came back and leaves the rest alone" do
    partial = api_response_for([{ period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom" }])
    RateApiClient.stub(:fetch_rates, partial) do
      RateRefreshService.refresh!
    end
    assert_equal 1, StoredRate.count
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
    RateApiClient.stub(:fetch_rates, raise_error) do
      assert_raises(RateApiClient::IntermittentError) { RateRefreshService.refresh! }
    end
    assert_equal 0, StoredRate.count
  end
end
