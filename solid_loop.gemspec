require_relative "lib/solid_loop/version"

Gem::Specification.new do |spec|
  spec.name        = "solid_loop"
  spec.version     = SolidLoop::VERSION
  spec.authors     = [ "Ruslan" ]
  spec.email       = [ "ru.ruslan@gmail.com" ]
  spec.homepage    = "https://github.com/ruslan/solid_loop"
  spec.summary     = "ActiveJob-backed infrastructure for autonomous AI agents in Rails."
  spec.description = "Infrastructure layer for running autonomous AI agents as long-lived Rails background processes (ActiveJob + PostgreSQL) using Middleware architecture and MCP tools."
  spec.license     = "MIT"
  spec.required_ruby_version = ">= 3.1"

  spec.metadata["source_code_uri"] = "https://github.com/ruslan/solid_loop"
  spec.metadata["changelog_uri"] = "https://github.com/ruslan/solid_loop/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["{app,config,db,lib,docs}/**/*", "MIT-LICENSE", "Rakefile", "README.md", "CHANGELOG.md", "CONTRIBUTING.md", "CODE_OF_CONDUCT.md"] -
      Dir["docs/{todo,design,plans}/**/*"]
  end

  spec.add_dependency "rails", ">= 7.1", "< 9"
  spec.add_dependency "faraday", "~> 2.0"
  spec.add_dependency "event_stream_parser", "~> 1.0"
end
