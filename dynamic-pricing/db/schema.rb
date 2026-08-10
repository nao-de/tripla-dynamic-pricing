# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[7.1].define(version: 2026_08_10_000002) do
  create_table "refresh_states", force: :cascade do |t|
    t.integer "consecutive_failures", default: 0, null: false
    t.datetime "next_attempt_allowed_at"
    t.string "last_error_class"
    t.string "last_error_message"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "stored_rates", force: :cascade do |t|
    t.string "period", null: false
    t.string "hotel", null: false
    t.string "room", null: false
    t.string "rate", null: false
    t.datetime "fetched_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["period", "hotel", "room"], name: "index_stored_rates_on_period_and_hotel_and_room", unique: true
  end

end
