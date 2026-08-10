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

  # The brief: a fetched rate is valid for 5 minutes. fetched_at is when the
  # fetch was sent, so this age can only ever overestimate the rate's real
  # age — the safe side of the rule. A rate is stale the moment its age
  # REACHES 300 seconds: at 299s it may be served, at exactly 300s it may not.
  #
  # A NEGATIVE age means the rate claims to be from the future — possible if
  # the server's clock is corrected backward (e.g. a time-sync step). Trusting
  # such a rate could serve it long past its real deadline, so it counts as
  # stale and one refresh re-stamps it with the corrected clock.
  VALID_FOR = 5.minutes

  def fresh?
    age = Time.current - fetched_at
    age >= 0 && age < VALID_FOR
  end
end
