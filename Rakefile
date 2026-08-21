require "bundler/setup"

APP_RAKEFILE = File.expand_path("test/dummy/Rakefile", __dir__)
load "rails/tasks/engine.rake"

require "bundler/gem_tasks"

# Development-only tasks live OUTSIDE lib/tasks/ so `Rails::Engine` never loads
# them into a host application's Rake (where same-named tasks merge and
# top-level constants collide). They are the gem's own tooling and are not
# packaged — see the gemspec's file list.
Dir[File.expand_path("tasks/*.rake", __dir__)].sort.each { |f| load f }
