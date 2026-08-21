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

    it "raises instead of guessing a position when the target is unknown" do
      builder = described_class.new([:a, :b])
      expect { builder.insert_before(:missing, :x) }
        .to raise_error(described_class::UnknownMiddleware, /:missing is not in this middleware stack/)
      expect(builder.middlewares).to eq([:a, :b])
    end
  end

  describe "#insert_after" do
    it "inserts after an existing target" do
      builder = described_class.new([:a, :b])
      builder.insert_after(:a, :x)
      expect(builder.middlewares).to eq([:a, :x, :b])
    end

    it "raises instead of appending when the target is unknown" do
      builder = described_class.new([:a, :b])
      expect { builder.insert_after(:missing, :x) }
        .to raise_error(described_class::UnknownMiddleware)
      expect(builder.middlewares).to eq([:a, :b])
    end
  end

  describe "#replace" do
    it "replaces an existing target in place" do
      builder = described_class.new([:a, :b])
      builder.replace(:b, :x)
      expect(builder.middlewares).to eq([:a, :x])
    end

    it "raises instead of appending when the target is not present" do
      builder = described_class.new([:a])
      expect { builder.replace(:missing, :x) }.to raise_error(described_class::UnknownMiddleware)
      expect(builder.middlewares).to eq([:a])
    end
  end

  it "removes a middleware with #delete" do
    builder = described_class.new([:a, :b])
    builder.delete(:a)
    expect(builder.middlewares).to eq([:b])
  end

  it "tolerates deleting a middleware that is not present" do
    builder = described_class.new([:a])
    expect { builder.delete(:missing) }.not_to raise_error
    expect(builder.middlewares).to eq([:a])
  end

  it "names the known middlewares in the error so a stale constant is diagnosable" do
    builder = described_class.new([String, Integer])
    expect { builder.insert_before(Float, :x) }
      .to raise_error(described_class::UnknownMiddleware, /String, Integer/)
  end
end
