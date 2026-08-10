require "test_helper"

class RefreshStateTest < ActiveSupport::TestCase
  # -- The doubling sequence, tested as a pure calculation --

  test "the wait doubles with each consecutive failure and caps at 300 seconds" do
    expected = [1, 2, 4, 8, 16, 32, 64, 128, 256, 300, 300]
    actual = (1..11).map { |failures| RefreshState.wait_seconds_after(failures) }
    assert_equal expected, actual
  end

  test "a failure starts a hold and remembers what went wrong" do
    freeze_time do
      state = RefreshState.current
      state.record_failure!(RateApiClient::ServerError.new("HTTP 500"))

      assert state.on_hold?
      assert_equal 1, state.consecutive_failures
      assert_equal Time.current + 1.second, state.next_attempt_allowed_at
      assert_equal "RateApiClient::ServerError", state.last_error_class
      assert_equal "HTTP 500", state.last_error_message
    end
  end

  test "consecutive failures double the hold" do
    freeze_time do
      state = RefreshState.current
      state.record_failure!(RateApiClient::ServerError.new("HTTP 500"))
      travel 1.second
      state.record_failure!(RateApiClient::ServerError.new("HTTP 500"))

      assert_equal 2, state.consecutive_failures
      assert_equal Time.current + 2.seconds, state.next_attempt_allowed_at
    end
  end

  test "the hold ends at exactly its deadline" do
    freeze_time do
      state = RefreshState.current
      # Two failures -> a 2-second hold, so the boundary lands on whole
      # seconds (the time-travel test helpers truncate fractional seconds).
      state.record_failure!(RateApiClient::ServerError.new("HTTP 500"))
      state.record_failure!(RateApiClient::ServerError.new("HTTP 500"))

      travel 1.second
      assert state.on_hold?, "one second into a two-second hold"
      travel 1.second
      assert_not state.on_hold?, "at the deadline itself, trying again is allowed"
    end
  end

  test "a success clears the hold and the failure count" do
    state = RefreshState.current
    state.record_failure!(RateApiClient::ServerError.new("HTTP 500"))
    state.record_success!

    assert_not state.on_hold?
    assert_equal 0, state.consecutive_failures
    assert_nil state.last_error_class
    assert_nil state.last_error_message
  end
end
