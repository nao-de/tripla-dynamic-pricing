require "test_helper"

# The race tests: many threads wanting a refresh at the same moment must
# produce exactly ONE rate API call, with everyone sharing the leader's
# outcome. These tests hold the leader mid-call with a latch (a Queue) until
# the waiter threads are running — so if waiting threads did NOT share the
# leader's result, they would reach the fake client and the call count would
# exceed 1, failing the test. Removing the lock makes these tests fail; that
# is what makes them proof rather than decoration.
#
# Threads must see each other's database writes, so the usual wrap-each-test-
# in-a-transaction isolation is off; cleanup is manual.
class RateRefreshCoordinationTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  teardown do
    StoredRate.delete_all
    RefreshState.delete_all
    coordination = Rails.application.config.x.rate_refresh_coordination
    coordination[:completed_rounds] = 0
    coordination[:outcome] = nil
  end

  WAITER_COUNT = 4

  def api_response_for(combinations)
    combinations.map do |c|
      { "period" => c[:period], "hotel" => c[:hotel], "room" => c[:room], "rate" => "100" }
    end
  end

  # Runs one leader + WAITER_COUNT waiters through refresh_shared! while the
  # leader is held inside the (fake) rate API call until all waiters have
  # started. Returns [api_call_count, results] where each result is either
  # [:value, ...] or [:error, exception_class].
  def run_race(leader_outcome:)
    api_calls = 0
    release_leader = Queue.new
    leader_inside_api = Queue.new

    fake_fetch = lambda do |attributes|
      api_calls += 1
      leader_inside_api << true   # signal: the leader is now mid-call
      release_leader.pop          # block until the test releases it
      raise leader_outcome if leader_outcome.is_a?(StandardError)
      api_response_for(attributes)
    end

    results = Array.new(1 + WAITER_COUNT)
    RateApiClient.stub(:fetch_rates, fake_fetch) do
      threads = [Thread.new do
        results[0] = begin
          [:value, RateRefreshService.refresh_shared!]
        rescue StandardError => e
          [:error, e.class]
        end
      end]

      leader_inside_api.pop # wait until the leader is provably mid-call

      # Start the waiters now — the leader is stuck inside the API call, so
      # every one of them wants a refresh while one is already in flight.
      WAITER_COUNT.times do |i|
        threads << Thread.new do
          results[i + 1] = begin
            [:value, RateRefreshService.refresh_shared!]
          rescue StandardError => e
            [:error, e.class]
          end
        end
      end
      sleep 0.2 # give the waiters time to reach the lock and block on it
      # Enough release tokens for every thread: with correct sharing only the
      # leader is inside the API call, so one is consumed and the rest are
      # harmless. If sharing were broken, every thread would be in the call —
      # they all release, and the api_calls assertion fails cleanly instead of
      # the test hanging.
      (1 + WAITER_COUNT).times { release_leader << true }
      threads.each(&:join)
    end
    [api_calls, results]
  end

  test "simultaneous requests on a successful refresh produce exactly one API call" do
    api_calls, results = run_race(leader_outcome: :success)
    assert_equal 1, api_calls, "waiters must share the leader's refresh, not fire their own"
    assert results.all? { |kind, _| kind == :value }, "everyone shares the leader's success"
    assert_equal 36, StoredRate.count
  end

  test "simultaneous requests on a FAILED refresh all receive the leader's error, still one API call" do
    error = RateApiClient::ServerError.new("HTTP 500")
    def error.retryable? = false # keep the race to a single call for this test

    api_calls, results = run_race(leader_outcome: error)
    assert_equal 1, api_calls, "a failed refresh must not trigger waiter retries"
    assert results.all? { |kind, klass| kind == :error && klass == RateApiClient::ServerError },
           "every waiter consumes the leader's error instead of retrying"
    assert_equal 0, StoredRate.count
  end

  test "a caller arriving after a round completed starts a new refresh" do
    api_calls = 0
    fake_fetch = lambda do |attributes|
      api_calls += 1
      api_response_for(attributes)
    end
    RateApiClient.stub(:fetch_rates, fake_fetch) do
      RateRefreshService.refresh_shared!
      RateRefreshService.refresh_shared!
    end
    assert_equal 2, api_calls, "sequential rounds are independent — sharing is only for in-flight waiters"
  end

  # -- Retry tier 2: the hold between failed refreshes --

  def fail_one_refresh!(api_calls_counter)
    always_failing = proc do
      api_calls_counter[:count] += 1
      raise RateApiClient::ServerError, "HTTP 500"
    end
    RateRefreshService.stub(:pause, nil) do
      RateApiClient.stub(:fetch_rates, always_failing) do
        assert_raises(RateApiClient::ServerError) { RateRefreshService.refresh_shared! }
      end
    end
  end

  test "after a failed refresh, the next attempt is refused instantly at zero upstream cost" do
    freeze_time do
      calls = { count: 0 }
      fail_one_refresh!(calls)
      assert_equal 3, calls[:count], "the failed refresh itself made its 3 tries"

      error = assert_raises(RateRefreshService::OnHoldError) { RateRefreshService.refresh_shared! }
      assert_equal 3, calls[:count], "an on-hold refusal must not touch the rate API"
      assert_equal "RateApiClient::ServerError", error.cause_class
      assert_includes error.message, "on hold"
    end
  end

  test "when the hold elapses, refreshing resumes and a success clears the hold" do
    freeze_time do
      calls = { count: 0 }
      fail_one_refresh!(calls)
      travel 1.second # first hold is 1s

      succeeding = lambda do |attributes|
        calls[:count] += 1
        api_response_for(attributes)
      end
      RateApiClient.stub(:fetch_rates, succeeding) do
        RateRefreshService.refresh_shared!
      end
      assert_equal 4, calls[:count], "after the hold, the rate API is tried again"
      assert_not RefreshState.current.on_hold?
      assert_equal 0, RefreshState.current.consecutive_failures
    end
  end

  test "an incomplete response starts the hold, pacing further attempts" do
    freeze_time do
      partial = ->(_attributes) { api_response_for([RateRefreshService::ALL_COMBINATIONS.first]) }
      RateApiClient.stub(:fetch_rates, partial) do
        assert_raises(RateRefreshService::IncompleteResponseError) { RateRefreshService.refresh_shared! }
      end
      assert RefreshState.current.on_hold?, "the missing rates must not be re-fetchable instantly"
      assert_equal 1, RefreshState.current.consecutive_failures

      # During the hold, another attempt is refused at zero upstream cost.
      never_called = proc { flunk "no rate API call may happen during the hold" }
      RateApiClient.stub(:fetch_rates, never_called) do
        assert_raises(RateRefreshService::OnHoldError) { RateRefreshService.refresh_shared! }
      end
    end
  end

  # -- Bookkeeping failures must never change what a round reports --

  def state_with_broken(method_name)
    state = RefreshState.create!
    state.define_singleton_method(method_name) { |*| raise ActiveRecord::StatementTimeout, "database busy" }
    state
  end

  test "a successful refresh survives a failing status write" do
    RefreshState.stub(:current, state_with_broken(:record_success!)) do
      RateApiClient.stub(:fetch_rates, ->(attrs) { api_response_for(attrs) }) do
        RateRefreshService.refresh_shared! # must not raise
      end
    end
    assert_equal 36, StoredRate.count, "the refresh's data stands even though bookkeeping failed"
  end

  test "a failed refresh reports its own error even when the status write also fails" do
    RefreshState.stub(:current, state_with_broken(:record_failure!)) do
      api_down = proc { raise RateApiClient::ServerError, "HTTP 500" }
      RateRefreshService.stub(:pause, nil) do
        RateApiClient.stub(:fetch_rates, api_down) do
          error = assert_raises(RateApiClient::ServerError) { RateRefreshService.refresh_shared! }
          assert_equal "HTTP 500", error.message, "the original error, not the bookkeeping one"
        end
      end
    end
  end

  test "each consecutive failed refresh doubles the hold" do
    freeze_time do
      calls = { count: 0 }
      fail_one_refresh!(calls)
      assert_equal Time.current + 1.second, RefreshState.current.next_attempt_allowed_at

      travel 1.second
      fail_one_refresh!(calls)
      assert_equal Time.current + 2.seconds, RefreshState.current.next_attempt_allowed_at

      travel 2.seconds
      fail_one_refresh!(calls)
      assert_equal Time.current + 4.seconds, RefreshState.current.next_attempt_allowed_at
    end
  end
end
