# This migration comes from solid_loop (originally 20260713000100)
class SolidLoopAddExecutionGuards < ActiveRecord::Migration[7.1]
  def change
    add_column :solid_loop_loops, :execution_token, :string
    add_column :solid_loop_tool_calls, :executed_at, :datetime
  end
end
