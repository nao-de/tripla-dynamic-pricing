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
end
