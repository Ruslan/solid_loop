require "rails_helper"

RSpec.describe SolidLoop::Configuration do
  subject(:config) { described_class.new }

  # A tiny real agent-like object exposing `mcps` (no stub/double — project
  # preference). `tool_lease_duration` only reads `mcps`.
  ToolAgentStub = Struct.new(:mcps) # rubocop:disable Lint/ConstantDefinitionInBlock

  describe "#tool_lease_duration" do
    it "strictly outlives the default tool timeout by the margin (no HTTP mcps)" do
      # The load-bearing invariant: a healthy long-running tool can never be
      # reclaimed because its lease outlives the tool client timeout.
      agent = ToolAgentStub.new([ { name: :t, toolset: Object } ])
      expect(config.tool_lease_duration(agent)).to eq(config.default_tool_timeout + config.lease_margin)
      expect(config.tool_lease_duration(agent)).to be > config.default_tool_timeout
    end

    it "outlives the SLOWEST HTTP MCP client timeout when it exceeds the default (HIGH)" do
      # An operator-set HTTP timeout above default_tool_timeout must be folded in,
      # or a HEALTHY long-running HTTP tool could be reclaimed → duplicate effect.
      config.default_tool_timeout = 100
      config.lease_margin = 10
      agent = ToolAgentStub.new([
        { name: :fast, url: "http://a", timeout: 30 },
        { name: :slow, url: "http://b", timeout: 900 },  # > default_tool_timeout
        { name: :local, toolset: Object }
      ])
      # max(100, 900) + 10
      expect(config.tool_lease_duration(agent)).to eq(910)
      expect(config.tool_lease_duration(agent)).to be > 900 # strictly outlives the slow client
    end

    it "uses the HTTP client default (60) when a url: entry omits :timeout" do
      config.default_tool_timeout = 50
      config.lease_margin = 5
      agent = ToolAgentStub.new([ { name: :h, url: "http://a" } ]) # no :timeout → 60
      expect(config.tool_lease_duration(agent)).to eq(65) # max(50, 60) + 5
    end

    it "falls back to default_tool_timeout for a nil agent or an unreadable mcps" do
      expect(config.tool_lease_duration(nil)).to eq(config.default_tool_timeout + config.lease_margin)
      raising = ToolAgentStub.new(nil)
      def raising.mcps = raise "boom"
      expect(config.tool_lease_duration(raising)).to eq(config.default_tool_timeout + config.lease_margin)
    end

    it "tracks a reconfigured tool timeout and margin" do
      config.default_tool_timeout = 120
      config.lease_margin = 30
      expect(config.tool_lease_duration).to eq(150)
    end
  end

  describe "margin enforcement" do
    it "rejects a non-positive lease_margin (the lease must outlive the timeout)" do
      expect { config.lease_margin = 0 }.to raise_error(ArgumentError, /must be > 0/)
      expect { config.lease_margin = -5 }.to raise_error(ArgumentError, /must be > 0/)
    end

    it "rejects a non-positive default_tool_timeout" do
      expect { config.default_tool_timeout = 0 }.to raise_error(ArgumentError, /must be > 0/)
    end
  end

  describe "lease_leak_grace (ceiling tied to max_duration)" do
    it "defaults to a positive grace period" do
      expect(config.lease_leak_grace).to be > 0
    end

    it "accepts a reconfigured positive grace" do
      config.lease_leak_grace = 120
      expect(config.lease_leak_grace).to eq(120)
    end

    it "rejects a non-positive grace" do
      expect { config.lease_leak_grace = 0 }.to raise_error(ArgumentError, /> 0/)
      expect { config.lease_leak_grace = -30 }.to raise_error(ArgumentError, /> 0/)
    end

    it "no longer exposes the removed lease_renew_ceiling_multiplier knob" do
      expect(config).not_to respond_to(:lease_renew_ceiling_multiplier)
      expect(config).not_to respond_to(:lease_renew_ceiling_multiplier=)
    end
  end

  describe "default_max_duration (leak-ceiling fallback)" do
    it "defaults to 2 hours (mirrors SolidLoop::Base#max_duration)" do
      expect(config.default_max_duration).to eq(2.hours.to_i)
    end

    it "accepts a reconfigured positive duration" do
      config.default_max_duration = 3600
      expect(config.default_max_duration).to eq(3600)
    end

    it "rejects a non-positive duration" do
      expect { config.default_max_duration = 0 }.to raise_error(ArgumentError, /> 0/)
      expect { config.default_max_duration = -1 }.to raise_error(ArgumentError, /> 0/)
    end
  end
end
