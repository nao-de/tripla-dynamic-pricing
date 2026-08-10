class CreateRefreshStates < ActiveRecord::Migration[7.1]
  def change
    # A single bookkeeping row (not one per rate): how many refreshes in a row
    # have failed, until when refreshing is on hold, and what the last failure
    # was. Lives in the database rather than memory so it survives restarts
    # and development-mode code reloading, and so any request can show the
    # specific last error rather than a generic message.
    create_table :refresh_states do |t|
      t.integer :consecutive_failures, null: false, default: 0
      t.datetime :next_attempt_allowed_at
      t.string :last_error_class
      t.string :last_error_message

      t.timestamps
    end
  end
end
