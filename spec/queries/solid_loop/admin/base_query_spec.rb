require "rails_helper"

RSpec.describe SolidLoop::Admin::BaseQuery, type: :model do
  describe "#call" do
    it "returns the scope unchanged by default" do
      scope = SolidLoop::Loop.all
      expect(described_class.new({}, scope: scope).call).to eq(scope)
    end
  end

  describe "#present_param" do
    def value_for(params, key)
      described_class.new(params, scope: nil).send(:present_param, key)
    end

    it "strips surrounding whitespace from string values" do
      expect(value_for({ q: "  hello  " }, :q)).to eq("hello")
    end

    it "returns nil for a blank string" do
      expect(value_for({ q: "   " }, :q)).to be_nil
    end

    it "returns nil for a missing key" do
      expect(value_for({}, :q)).to be_nil
    end

    it "returns non-string values via presence" do
      expect(value_for({ q: 5 }, :q)).to eq(5)
    end

    it "returns nil for a blank non-string value" do
      expect(value_for({ q: [] }, :q)).to be_nil
    end
  end
end
