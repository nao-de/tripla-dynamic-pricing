class CreateStoredRates < ActiveRecord::Migration[7.1]
  def change
    create_table :stored_rates do |t|
      t.string :period, null: false
      t.string :hotel, null: false
      t.string :room, null: false
      # Always text — RateApiClient normalizes the API's inconsistent
      # number-or-text rate values before they get here.
      t.string :rate, null: false
      # When the fetch that produced this rate was SENT — the start of the
      # rate's 5-minute validity window.
      t.datetime :fetched_at, null: false

      t.timestamps
    end

    # One row per combination; refreshes update rows in place.
    add_index :stored_rates, [:period, :hotel, :room], unique: true
  end
end
