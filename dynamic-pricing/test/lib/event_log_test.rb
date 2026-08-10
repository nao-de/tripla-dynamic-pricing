require "test_helper"

class EventLogTest < ActiveSupport::TestCase
  test "formats an event as one line of key=value pairs" do
    line = EventLog.line(:rate_api_call, { try: 1, duration_ms: 14, outcome: :ok })
    assert_equal "event=rate_api_call try=1 duration_ms=14 outcome=ok", line
  end

  test "quotes values containing spaces so the line stays parseable" do
    line = EventLog.line(:refresh_failed, { error: "no answer in 2s" })
    assert_equal 'event=refresh_failed error="no answer in 2s"', line
  end

  test "a served lookup emits a structured rate_lookup event" do
    captured = StringIO.new
    original_logger = Rails.logger
    Rails.logger = Logger.new(captured)

    StoredRate.create!(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom",
                       rate: "15000", fetched_at: Time.current)
    service = Api::V1::PricingService.new(period: "Summer", hotel: "FloatingPointResort",
                                          room: "SingletonRoom")
    service.run

    assert service.valid?
    assert_includes captured.string,
                    "event=rate_lookup period=Summer hotel=FloatingPointResort room=SingletonRoom outcome=served_fresh"
  ensure
    Rails.logger = original_logger
  end
end
