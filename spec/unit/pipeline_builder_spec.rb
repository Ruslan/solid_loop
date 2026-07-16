require "rails_helper"

RSpec.describe SolidLoop::Pipeline::Builder do
  it "duplicates the seed middleware list instead of mutating it" do
    seed = [:a, :b]
    builder = described_class.new(seed)
    builder.use(:c)
    expect(seed).to eq([:a, :b])
    expect(builder.middlewares).to eq([:a, :b, :c])
  end

  it "appends with #use" do
    builder = described_class.new
    builder.use(:x)
    expect(builder.middlewares).to eq([:x])
  end

  describe "#insert_before" do
    it "inserts before an existing target" do
      builder = described_class.new([:a, :b])
      builder.insert_before(:b, :x)
      expect(builder.middlewares).to eq([:a, :x, :b])
    end

    it "inserts at the front when the target is unknown" do
      builder = described_class.new([:a, :b])
      builder.insert_before(:missing, :x)
      expect(builder.middlewares).to eq([:x, :a, :b])
    end
  end

  describe "#insert_after" do
    it "inserts after an existing target" do
      builder = described_class.new([:a, :b])
      builder.insert_after(:a, :x)
      expect(builder.middlewares).to eq([:a, :x, :b])
    end

    it "inserts after the last element when the target is unknown" do
      builder = described_class.new([:a, :b])
      builder.insert_after(:missing, :x)
      expect(builder.middlewares).to eq([:a, :b, :x])
    end
  end

  describe "#replace" do
    it "replaces an existing target in place" do
      builder = described_class.new([:a, :b])
      builder.replace(:b, :x)
      expect(builder.middlewares).to eq([:a, :x])
    end

    it "appends when the target is not present" do
      builder = described_class.new([:a])
      builder.replace(:missing, :x)
      expect(builder.middlewares).to eq([:a, :x])
    end
  end

  it "removes a middleware with #delete" do
    builder = described_class.new([:a, :b])
    builder.delete(:a)
    expect(builder.middlewares).to eq([:b])
  end
end
