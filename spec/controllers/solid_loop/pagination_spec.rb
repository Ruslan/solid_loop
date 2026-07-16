require "rails_helper"

# Exercises the private #paginate helper on ApplicationController directly,
# without going through the full request stack.
RSpec.describe SolidLoop::ApplicationController, type: :controller do
  def paginate(scope, params: {}, per_page: 50)
    controller.params = ActionController::Parameters.new(params)
    controller.send(:paginate, scope, per_page: per_page)
  end

  let(:scope) { SolidLoop::Loop.order(:id) }

  describe "#paginate" do
    it "returns the first page metadata for an empty scope" do
      result = paginate(scope)

      expect(result[:records].to_a).to eq([])
      expect(result[:current_page]).to eq(1)
      expect(result[:total_count]).to eq(0)
      expect(result[:total_pages]).to eq(0)
      expect(result[:prev_page]).to be_nil
      expect(result[:next_page]).to be_nil
      expect(result[:per_page]).to eq(50)
    end

    it "computes page counts and slices records" do
      loops = create_list(:solid_loop_loop, 5)

      result = paginate(scope, params: { page: "1" }, per_page: 2)

      expect(result[:records].to_a).to eq(loops.first(2))
      expect(result[:total_count]).to eq(5)
      expect(result[:total_pages]).to eq(3)
      expect(result[:current_page]).to eq(1)
      expect(result[:prev_page]).to be_nil
      expect(result[:next_page]).to eq(2)
    end

    it "returns the requested middle page with prev and next links" do
      loops = create_list(:solid_loop_loop, 5)

      result = paginate(scope, params: { page: "2" }, per_page: 2)

      expect(result[:records].to_a).to eq(loops[2, 2])
      expect(result[:current_page]).to eq(2)
      expect(result[:prev_page]).to eq(1)
      expect(result[:next_page]).to eq(3)
    end

    it "clamps a too-large page to the last page" do
      create_list(:solid_loop_loop, 5)

      result = paginate(scope, params: { page: "99" }, per_page: 2)

      expect(result[:current_page]).to eq(3)
      expect(result[:next_page]).to be_nil
      expect(result[:records].size).to eq(1)
    end

    it "clamps a non-positive page to the first page" do
      create_list(:solid_loop_loop, 3)

      result = paginate(scope, params: { page: "0" }, per_page: 2)

      expect(result[:current_page]).to eq(1)
    end

    it "defaults to page 1 when no page param is present" do
      create_list(:solid_loop_loop, 3)

      result = paginate(scope, per_page: 2)

      expect(result[:current_page]).to eq(1)
    end
  end
end
