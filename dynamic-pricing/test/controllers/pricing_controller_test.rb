require "test_helper"

class Api::V1::PricingControllerTest < ActionDispatch::IntegrationTest
  # Fakes the rate API answering every requested combination with this rate.
  def full_api_response(rate: "15000")
    ->(attributes) { attributes.map { |c| c.merge("rate" => rate).stringify_keys } }
  end

  def store_fresh_rate(rate: "15000")
    StoredRate.create!(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom",
                       rate: rate, fetched_at: Time.current)
  end

  test "should get pricing with all parameters" do
    RateApiClient.stub(:fetch_rates, full_api_response) do
      get api_v1_pricing_url, params: {
        period: "Summer",
        hotel: "FloatingPointResort",
        room: "SingletonRoom"
      }

      assert_response :success
      assert_equal "application/json", @response.media_type

      json_response = JSON.parse(@response.body)
      assert_equal "15000", json_response["rate"]
    end
  end

  test "should return error when rate API fails" do
    api_down = proc { raise RateApiClient::ServerError, "HTTP 500" }
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, api_down) do
        get api_v1_pricing_url, params: {
          period: "Summer",
          hotel: "FloatingPointResort",
          room: "SingletonRoom"
        }

        assert_response :bad_request
        assert_equal "application/json", @response.media_type

        json_response = JSON.parse(@response.body)
        assert_includes json_response["error"], "temporarily unavailable"
      end
    end
  end

  test "the response says when the served rate was fetched" do
    freeze_time do
      store_fresh_rate
      get api_v1_pricing_url, params: {
        period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
      }
      assert_response :success
      assert_equal Time.current.utc.iso8601, JSON.parse(@response.body)["fetched_at"]
    end
  end

  test "a fresh stored rate is served without any rate API call" do
    store_fresh_rate(rate: "42000")
    never_called = proc { flunk "the rate API must not be called when the stored rate is fresh" }

    RateApiClient.stub(:fetch_rates, never_called) do
      get api_v1_pricing_url, params: {
        period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
      }
      assert_response :success
      assert_equal "42000", JSON.parse(@response.body)["rate"]
    end
  end

  test "a stale stored rate triggers exactly one refresh and serves the new rate" do
    stale = store_fresh_rate(rate: "11111")
    stale.update!(fetched_at: 6.minutes.ago)

    api_calls = 0
    counting_response = lambda do |attributes|
      api_calls += 1
      attributes.map { |c| c.merge("rate" => "22222").stringify_keys }
    end
    RateApiClient.stub(:fetch_rates, counting_response) do
      get api_v1_pricing_url, params: {
        period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
      }
      assert_response :success
      assert_equal "22222", JSON.parse(@response.body)["rate"],
                   "the stale 11111 must never be served"
      assert_equal 1, api_calls
    end
  end

  test "a refresh that omits the requested combination yields a clear error, not a stale rate" do
    stale = store_fresh_rate(rate: "11111")
    stale.update!(fetched_at: 6.minutes.ago)

    # The API answers, but without the combination this user asked about.
    partial_response = lambda do |_attributes|
      [{ "period" => "Winter", "hotel" => "GitawayHotel", "room" => "RestfulKing", "rate" => "9" }]
    end
    RateApiClient.stub(:fetch_rates, partial_response) do
      get api_v1_pricing_url, params: {
        period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
      }
      assert_response :bad_request
      assert_includes JSON.parse(@response.body)["error"], "No fresh rate"
    end
  end

  test "should return error without any parameters" do
    get api_v1_pricing_url

    assert_response :bad_request
    assert_equal "application/json", @response.media_type

    json_response = JSON.parse(@response.body)
    assert_includes json_response["error"], "Missing required parameters"
  end

  test "should handle empty parameters" do
    get api_v1_pricing_url, params: {
      period: "",
      hotel: "",
      room: ""
    }

    assert_response :bad_request
    assert_equal "application/json", @response.media_type

    json_response = JSON.parse(@response.body)
    assert_includes json_response["error"], "Missing required parameters"
  end

  test "should reject invalid period" do
    get api_v1_pricing_url, params: {
      period: "summer-2024",
      hotel: "FloatingPointResort",
      room: "SingletonRoom"
    }

    assert_response :bad_request
    assert_equal "application/json", @response.media_type

    json_response = JSON.parse(@response.body)
    assert_includes json_response["error"], "Invalid period"
  end

  test "should reject invalid hotel" do
    get api_v1_pricing_url, params: {
      period: "Summer",
      hotel: "InvalidHotel",
      room: "SingletonRoom"
    }

    assert_response :bad_request
    assert_equal "application/json", @response.media_type

    json_response = JSON.parse(@response.body)
    assert_includes json_response["error"], "Invalid hotel"
  end

  test "should reject invalid room" do
    get api_v1_pricing_url, params: {
      period: "Summer",
      hotel: "FloatingPointResort",
      room: "InvalidRoom"
    }

    assert_response :bad_request
    assert_equal "application/json", @response.media_type

    json_response = JSON.parse(@response.body)
    assert_includes json_response["error"], "Invalid room"
  end
end
