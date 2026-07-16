require "simplecov"
require "simplecov-json"

SimpleCov.start do
  command_name ENV.fetch("COVERAGE_NAME", "RSpec")
  use_merging true
  merge_timeout 3600

  enable_coverage :branch
  track_files "app/**/*.rb"

  add_filter "/spec/"
  add_filter "/test/"

  add_group "Dialects",       "app/services/solid_loop/dialects"
  add_group "Adapters",       "app/services/solid_loop/adapters"
  add_group "Middlewares",    "app/services/solid_loop/middlewares"
  add_group "Tool MW",        "app/services/solid_loop/tool_middlewares"
  add_group "Usage Parsers",  "app/services/solid_loop/llm_usage_parser"
  add_group "Models",         "app/models"
  add_group "Jobs",           "app/jobs"

  formatter SimpleCov::Formatter::MultiFormatter.new([
    SimpleCov::Formatter::HTMLFormatter,
    SimpleCov::Formatter::JSONFormatter
  ])
end

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups
  config.filter_run_when_matching :focus
  config.disable_monkey_patching!
  config.warnings = true
  config.order = :random
  Kernel.srand config.seed
end
