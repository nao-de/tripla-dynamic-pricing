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
end
