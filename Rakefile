require "bundler/setup"

APP_RAKEFILE = File.expand_path("test/dummy/Rakefile", __dir__)
load "rails/tasks/engine.rake"

require "bundler/gem_tasks"

# Top-level alias so `rake coverage:report` works alongside `rake app:coverage:report`
namespace :coverage do
  task(:report, [:sort, :filter, :git]) { |t, args| Rake::Task["app:coverage:report"].invoke(*args.to_a) }
end
