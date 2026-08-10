# Retry tier 2's bookkeeping: after a whole refresh fails (all 3 tries), a
# waiting period starts before anyone may try again — 1s, doubling with each
# consecutive failure, capped at 5 minutes, reset by any success. The cap is
# the quota's protection during an outage: at one attempt per 300s, even a
# 24-hour outage costs ~885 of the 1,000 daily calls (see README decision 6).
#
# One row for the whole app (rates share fate — they refresh together).
class RefreshState < ApplicationRecord
  BASE_WAIT_SECONDS = 1
  MAX_WAIT_SECONDS = 300

  def self.current
    first || create!
  end

  # Pure function, so the doubling sequence is directly testable:
  # 1 failure -> 1s, 2 -> 2s, 3 -> 4s ... capped at 300s.
  def self.wait_seconds_after(consecutive_failures)
    [BASE_WAIT_SECONDS * (2**(consecutive_failures - 1)), MAX_WAIT_SECONDS].min
  end

  def on_hold?
    next_attempt_allowed_at.present? && Time.current < next_attempt_allowed_at
  end

  def record_failure!(error)
    self.consecutive_failures += 1
    self.next_attempt_allowed_at = Time.current + self.class.wait_seconds_after(consecutive_failures)
    self.last_error_class = error.class.name
    self.last_error_message = error.message
    save!
  end

  def record_success!
    update!(consecutive_failures: 0, next_attempt_allowed_at: nil,
            last_error_class: nil, last_error_message: nil)
  end
end
