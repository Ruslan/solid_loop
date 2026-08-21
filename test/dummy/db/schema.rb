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

ActiveRecord::Schema[8.1].define(version: 2026_08_19_080232) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "solid_loop_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.float "duration", default: 0.0, null: false
    t.bigint "eventable_id", null: false
    t.string "eventable_type", null: false
    t.jsonb "headers", default: {}, null: false
    t.string "http_method", null: false
    t.text "log"
    t.bigint "loop_id"
    t.bigint "message_id"
    t.string "name", null: false
    t.string "principal_key"
    t.jsonb "request_data", default: {}
    t.jsonb "response_data", default: {}
    t.string "tool_call_id"
    t.datetime "updated_at", null: false
    t.string "url"
    t.index ["created_at"], name: "index_solid_loop_events_on_created_at"
    t.index ["eventable_type", "eventable_id"], name: "index_solid_loop_events_on_eventable"
    t.index ["loop_id"], name: "index_solid_loop_events_on_loop_id"
    t.index ["message_id"], name: "index_solid_loop_events_on_message_id"
    t.index ["tool_call_id"], name: "index_solid_loop_events_on_tool_call_id"
  end

  create_table "solid_loop_loops", force: :cascade do |t|
    t.string "agent_class_name"
    t.decimal "cost", precision: 15, scale: 10, default: "0.0", null: false
    t.datetime "created_at", null: false
    t.float "duration_generation", default: 0.0, null: false
    t.float "duration_parsing", default: 0.0, null: false
    t.float "duration_tools", default: 0.0, null: false
    t.float "duration_total", default: 0.0, null: false
    t.text "error_message"
    t.string "execution_token"
    t.datetime "frozen_at"
    t.datetime "lease_expires_at"
    t.jsonb "metadata", default: {}, null: false
    t.boolean "observe_enabled", default: false, null: false
    t.jsonb "state", default: {}, null: false
    t.string "status", default: "init", null: false
    t.integer "step_count", default: 0, null: false
    t.bigint "subject_id"
    t.string "subject_type"
    t.string "title"
    t.integer "tokens_completion", default: 0, null: false
    t.integer "tokens_prompt", default: 0, null: false
    t.integer "tokens_prompt_cached", default: 0, null: false
    t.integer "tokens_total", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["status", "lease_expires_at"], name: "index_solid_loop_loops_on_status_and_lease"
    t.index ["status"], name: "index_solid_loop_loops_on_status"
    t.index ["subject_type", "subject_id"], name: "index_solid_loop_loops_on_subject"
    t.check_constraint "lease_expires_at IS NULL OR status::text = 'running'::text", name: "lease_requires_running"
    t.check_constraint "status::text <> 'running'::text OR execution_token IS NOT NULL", name: "running_requires_token"
  end

  create_table "solid_loop_mcp_inbound_sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "last_used_at"
    t.string "mount_key"
    t.string "principal"
    t.string "principal_key"
    t.string "server_name", null: false
    t.string "session_id", null: false
    t.datetime "terminated_at"
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "index_solid_loop_mcp_inbound_sessions_on_created_at"
    t.index ["mount_key", "session_id"], name: "index_solid_loop_mcp_inbound_sessions_on_mount_and_session"
    t.index ["server_name"], name: "index_solid_loop_mcp_inbound_sessions_on_server_name"
    t.index ["session_id"], name: "index_solid_loop_mcp_inbound_sessions_on_session_id", unique: true
  end

  create_table "solid_loop_mcp_sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "loop_id", null: false
    t.string "mcp_name", null: false
    t.jsonb "metadata", default: {}, null: false
    t.string "session_id", null: false
    t.string "transport_kind", default: "http", null: false
    t.datetime "updated_at", null: false
    t.index ["loop_id", "mcp_name"], name: "index_solid_loop_mcp_sessions_on_loop_id_and_mcp_name", unique: true
    t.index ["loop_id"], name: "index_solid_loop_mcp_sessions_on_loop_id"
  end

  create_table "solid_loop_mcp_tools", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "description"
    t.jsonb "input_schema", default: {}, null: false
    t.bigint "mcp_session_id", null: false
    t.string "name", null: false
    t.datetime "updated_at", null: false
    t.index ["mcp_session_id", "name"], name: "index_solid_loop_mcp_tools_on_mcp_session_id_and_name", unique: true
    t.index ["mcp_session_id"], name: "index_solid_loop_mcp_tools_on_mcp_session_id"
  end

  create_table "solid_loop_messages", force: :cascade do |t|
    t.text "content"
    t.bigint "conversation_order"
    t.decimal "cost", precision: 15, scale: 10, default: "0.0", null: false
    t.datetime "created_at", null: false
    t.float "duration_generation", default: 0.0, null: false
    t.float "duration_thinking", default: 0.0, null: false
    t.text "error_message"
    t.boolean "is_hidden", default: false, null: false
    t.bigint "loop_id", null: false
    t.jsonb "metadata", default: {}, null: false
    t.text "reasoning_content"
    t.string "role", null: false
    t.string "status", null: false
    t.boolean "steering", default: false, null: false
    t.integer "tokens_completion", default: 0, null: false
    t.integer "tokens_prompt", default: 0, null: false
    t.integer "tokens_prompt_cached", default: 0, null: false
    t.integer "tokens_total", default: 0, null: false
    t.string "tool_call_id"
    t.jsonb "tool_calls_raw", default: [], null: false
    t.float "tps", default: 0.0, null: false
    t.float "ttft", default: 0.0, null: false
    t.datetime "updated_at", null: false
    t.index ["loop_id", "conversation_order"], name: "index_solid_loop_messages_on_loop_id_and_conversation_order"
    t.index ["loop_id", "id"], name: "index_solid_loop_messages_on_pending_steering", where: "(steering AND ((status)::text = 'pending'::text))"
    t.index ["loop_id", "is_hidden"], name: "index_solid_loop_messages_on_loop_id_and_is_hidden"
    t.index ["loop_id"], name: "index_solid_loop_messages_on_loop_id"
    t.index ["role"], name: "index_solid_loop_messages_on_role"
    t.index ["tool_call_id"], name: "index_solid_loop_messages_on_tool_call_id"
  end

  create_table "solid_loop_tool_calls", force: :cascade do |t|
    t.jsonb "arguments", default: {}, null: false
    t.datetime "created_at", null: false
    t.float "duration", default: 0.0, null: false
    t.text "error_message"
    t.datetime "executed_at"
    t.string "function_name", null: false
    t.boolean "is_success"
    t.string "lease_token"
    t.datetime "leased_until"
    t.bigint "mcp_session_id"
    t.bigint "message_id", null: false
    t.jsonb "metadata", default: {}, null: false
    t.text "result"
    t.string "tool_call_id", null: false
    t.datetime "updated_at", null: false
    t.index ["leased_until"], name: "index_solid_loop_tool_calls_on_leased_until_unresolved", where: "(executed_at IS NULL)"
    t.index ["mcp_session_id"], name: "index_solid_loop_tool_calls_on_mcp_session_id"
    t.index ["message_id", "tool_call_id"], name: "index_solid_loop_tool_calls_on_message_id_and_tool_call_id", unique: true
    t.index ["message_id"], name: "index_solid_loop_tool_calls_on_message_id"
    t.index ["metadata"], name: "index_solid_loop_tool_calls_on_metadata", opclass: :jsonb_path_ops, using: :gin
    t.check_constraint "(lease_token IS NULL) = (leased_until IS NULL)", name: "tool_lease_pair_both_or_neither"
  end

  add_foreign_key "solid_loop_mcp_sessions", "solid_loop_loops", column: "loop_id"
  add_foreign_key "solid_loop_mcp_tools", "solid_loop_mcp_sessions", column: "mcp_session_id"
  add_foreign_key "solid_loop_messages", "solid_loop_loops", column: "loop_id"
  add_foreign_key "solid_loop_tool_calls", "solid_loop_mcp_sessions", column: "mcp_session_id"
  add_foreign_key "solid_loop_tool_calls", "solid_loop_messages", column: "message_id"
end
