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

        assert_response :bad_gateway
        assert_equal "application/json", @response.media_type

        json_response = JSON.parse(@response.body)
        assert_includes json_response["error"], "failed while calculating"
      end
    end
  end

  # -- Each way the pricing model fails gets its own status and message --

  def request_pricing_with_api_raising(error)
    raising = proc { raise error }
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, raising) do
        get api_v1_pricing_url, params: {
          period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
        }
      end
    end
    JSON.parse(@response.body)["error"]
  end

  test "a pricing model timeout returns 504 with a clear message" do
    message = request_pricing_with_api_raising(RateApiClient::TimeoutError.new("no answer in 2s"))
    assert_response :gateway_timeout
    assert_includes message, "took too long"
  end

  test "an unreachable pricing model returns 502 with a clear message" do
    message = request_pricing_with_api_raising(RateApiClient::ConnectionFailedError.new("refused"))
    assert_response :bad_gateway
    assert_includes message, "could not be reached"
  end

  test "a spent daily allowance returns 503 with a clear message" do
    message = request_pricing_with_api_raising(RateApiClient::QuotaExhaustedError.new("HTTP 429"))
    assert_response :service_unavailable
    assert_includes message, "daily allowance"
  end

  test "a rejected token returns 502 and admits the fault is ours" do
    message = request_pricing_with_api_raising(RateApiClient::AuthError.new("HTTP 401"))
    assert_response :bad_gateway
    assert_includes message, "our side, not yours"
  end

  test "while lookups are paused after failures, requests get 503 and a Retry-After header" do
    freeze_time do
      # First request: the refresh fails outright, starting the hold.
      request_pricing_with_api_raising(RateApiClient::ServerError.new("HTTP 500"))
      assert_response :bad_gateway

      # Second request arrives during the hold: refused instantly, told when to retry.
      never_called = proc { flunk "no rate API call may happen during the hold" }
      RateApiClient.stub(:fetch_rates, never_called) do
        get api_v1_pricing_url, params: {
          period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
        }
      end
      assert_response :service_unavailable
      assert_includes JSON.parse(@response.body)["error"], "paused"
      assert_equal "1", @response.headers["Retry-After"]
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

  test "a stale rate is withheld when the refresh fails — an error, never the stale value" do
    stale = store_fresh_rate(rate: "11111")
    stale.update!(fetched_at: 6.minutes.ago)

    api_down = proc { raise RateApiClient::ServerError, "HTTP 500" }
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, api_down) do
        get api_v1_pricing_url, params: {
          period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
        }
      end
    end

    assert_response :bad_gateway
    body = JSON.parse(@response.body)
    assert_nil body["rate"], "a stale rate must never leak out through the failure path"
    refute_includes @response.body, "11111"
  end

  test "a stale rate is withheld while refreshes are on hold" do
    freeze_time do
      stale = store_fresh_rate(rate: "11111")
      stale.update!(fetched_at: 6.minutes.ago)

      # First request fails the refresh and starts the hold...
      api_down = proc { raise RateApiClient::ServerError, "HTTP 500" }
      RateRefreshService.stub(:pause, nil) do
        RateApiClient.stub(:fetch_rates, api_down) do
          get api_v1_pricing_url, params: {
            period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
          }
        end
      end

      # ...second request during the hold: still no stale rate, still an error.
      never_called = proc { flunk "no rate API call may happen during the hold" }
      RateApiClient.stub(:fetch_rates, never_called) do
        get api_v1_pricing_url, params: {
          period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
        }
      end
      assert_response :service_unavailable
      refute_includes @response.body, "11111"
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
      assert_response :service_unavailable
      body = JSON.parse(@response.body)
      assert_includes body["error"], "left this room's rate out"
      assert_nil body["rate"], "the stale 11111 must never be served"
    end
  end

  # The hole this design must not have: an API that persistently leaves one
  # rate out of otherwise-successful answers. Before the fix, each request for
  # the missing rate triggered its own refresh — API spending at user-traffic
  # speed. This test fails on that version (3 calls instead of 1).
  test "repeated requests for a persistently missing rate do not each spend an API call" do
    freeze_time do
      api_calls = 0
      always_missing_mine = lambda do |_attributes|
        api_calls += 1
        [{ "period" => "Winter", "hotel" => "GitawayHotel", "room" => "RestfulKing", "rate" => "9" }]
      end
      RateApiClient.stub(:fetch_rates, always_missing_mine) do
        3.times do
          get api_v1_pricing_url, params: {
            period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
          }
          assert_response :service_unavailable
        end
      end
      assert_equal 1, api_calls,
                   "the pause must stop request traffic from converting into API calls"
    end
  end

  test "a partial refresh still serves the rates it did return" do
    stale = store_fresh_rate(rate: "11111")
    stale.update!(fetched_at: 6.minutes.ago)

    # The API returns ONLY the combination this user wants — incomplete
    # overall, but containing exactly the data this request needs.
    only_mine = lambda do |_attributes|
      [{ "period" => "Summer", "hotel" => "FloatingPointResort",
         "room" => "SingletonRoom", "rate" => "22222" }]
    end
    RateApiClient.stub(:fetch_rates, only_mine) do
      get api_v1_pricing_url, params: {
        period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom"
      }
      assert_response :success
      assert_equal "22222", JSON.parse(@response.body)["rate"],
                   "data that arrived must be served even though the refresh counts as failed"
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
