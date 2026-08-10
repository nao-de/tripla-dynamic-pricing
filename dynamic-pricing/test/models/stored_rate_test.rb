require "test_helper"

class StoredRateTest < ActiveSupport::TestCase
  def valid_attributes
    { period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom",
      rate: "15000", fetched_at: Time.current }
  end

  test "stores a rate and finds it by its three attributes" do
    StoredRate.create!(valid_attributes)
    found = StoredRate.find_rate(period: "Summer", hotel: "FloatingPointResort", room: "SingletonRoom")
    assert_equal "15000", found.rate
  end

  test "find_rate returns nil for a combination that was never stored" do
    assert_nil StoredRate.find_rate(period: "Winter", hotel: "GitawayHotel", room: "RestfulKing")
  end

  test "refuses a second row for the same combination" do
    StoredRate.create!(valid_attributes)
    duplicate = StoredRate.new(valid_attributes.merge(rate: "99999"))
    assert_not duplicate.valid?
  end

  test "the database itself enforces one row per combination" do
    StoredRate.create!(valid_attributes)
    duplicate = StoredRate.new(valid_attributes.merge(rate: "99999"))
    assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
  end

  test "refuses a row with no rate value" do
    incomplete = StoredRate.new(valid_attributes.except(:rate))
    assert_not incomplete.valid?
  end

  test "refuses a row with no fetched_at" do
    incomplete = StoredRate.new(valid_attributes.except(:fetched_at))
    assert_not incomplete.valid?
  end

  # -- The 5-minute freshness boundary, tested at 299 / 300 / 301 seconds --

  test "a just-fetched rate is fresh" do
    freeze_time do
      assert StoredRate.new(valid_attributes).fresh?
    end
  end

  test "a rate is still fresh one second before the 5-minute mark" do
    freeze_time do
      rate = StoredRate.new(valid_attributes)
      travel 299.seconds
      assert rate.fresh?
    end
  end

  test "a rate is stale at exactly 5 minutes" do
    freeze_time do
      rate = StoredRate.new(valid_attributes)
      travel 300.seconds
      assert_not rate.fresh?
    end
  end

  test "a rate is stale after the 5-minute mark" do
    freeze_time do
      rate = StoredRate.new(valid_attributes)
      travel 301.seconds
      assert_not rate.fresh?
    end
  end

  test "a rate stamped in the future counts as stale" do
    # A backward clock correction can leave stored rates claiming to be from
    # the future; trusting them could serve rates long past their deadline.
    rate = StoredRate.new(valid_attributes.merge(fetched_at: 2.minutes.from_now))
    assert_not rate.fresh?
  end
end
