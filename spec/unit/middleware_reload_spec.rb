require "rails_helper"

RSpec.describe "middleware stack reloading" do
  after { SolidLoop.reset_middlewares! }

  it "rebuilds the stacks from currently loaded constants" do
    before_stack = SolidLoop.llm_middlewares
    SolidLoop.reset_middlewares!

    expect(SolidLoop.llm_middlewares).not_to equal(before_stack)
    expect(SolidLoop.llm_middlewares.middlewares)
      .to eq(before_stack.middlewares)
  end

  it "resets the tool stack too" do
    before_stack = SolidLoop.tool_middlewares
    SolidLoop.reset_middlewares!

    expect(SolidLoop.tool_middlewares).not_to equal(before_stack)
  end

  it "drops host customization along with the memo, so to_prepare re-applies it" do
    SolidLoop.llm_middlewares.use(:host_added)
    expect(SolidLoop.llm_middlewares.middlewares).to include(:host_added)

    SolidLoop.reset_middlewares!

    # Without this, a host `to_prepare` that re-inserts on every reload would
    # stack duplicate copies onto a never-cleared array.
    expect(SolidLoop.llm_middlewares.middlewares).not_to include(:host_added)
  end

  it "leaves a positional insert working against freshly loaded constants" do
    SolidLoop.reset_middlewares!
    builder = SolidLoop::Pipeline::Builder.new(SolidLoop.llm_middlewares.middlewares)

    expect { builder.insert_before(SolidLoop::Middlewares::NetworkCalling, :probe) }
      .not_to raise_error

    expect(builder.middlewares.index(:probe))
      .to eq(builder.middlewares.index(SolidLoop::Middlewares::NetworkCalling) - 1)
  end
end
