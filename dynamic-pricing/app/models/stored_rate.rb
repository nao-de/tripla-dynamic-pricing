# One saved price: the rate for a (period, hotel, room) combination and when
# it was fetched from the rate API. There are only 36 possible combinations
# (4 periods x 3 hotels x 3 rooms), so this table never exceeds 36 rows —
# refreshes update the existing rows rather than adding new ones.
class StoredRate < ApplicationRecord
  validates :period, :hotel, :room, :rate, :fetched_at, presence: true
  # The database's unique index is the real guarantee under concurrency;
  # this validation just gives a friendlier error in ordinary use.
  validates :period, uniqueness: { scope: [:hotel, :room] }

  def self.find_rate(period:, hotel:, room:)
    find_by(period: period, hotel: hotel, room: room)
  end
end
