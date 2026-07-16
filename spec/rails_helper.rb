require "spec_helper"

ENV["RAILS_ENV"] = "test"
require_relative "../test/dummy/config/environment"

abort("The Rails environment is running in production mode!") if Rails.env.production?

require "rspec/rails"
require "webmock/rspec"
require "factory_bot_rails"

ActiveRecord::Migrator.migrations_paths = [
  File.expand_path("../test/dummy/db/migrate", __dir__)
]

GEM_ROOT = File.expand_path("..", __dir__)

Dir[File.join(GEM_ROOT, "spec/support/**/*.rb")].sort.each { |f| require f }

FactoryBot.definition_file_paths = [File.join(GEM_ROOT, "spec/factories")]
FactoryBot.reload

begin
  ActiveRecord::Migration.maintain_test_schema!
rescue ActiveRecord::PendingMigrationError => e
  abort e.to_s.strip
end

RSpec.configure do |config|
  config.use_transactional_fixtures = true
  config.infer_spec_type_from_file_location!
  config.filter_rails_from_backtrace!
  config.include FactoryBot::Syntax::Methods

  # The lease renewer is a process-wide singleton with one long-lived background
  # thread + one dedicated DB connection. Tear it down after each
  # example so no renewer thread/connection/registration leaks across examples and
  # so a per-example "clean exit / baseline thread count" assertion is meaningful.
  config.after(:each) { SolidLoop::LeaseRenewer.reset_instance! }
end
