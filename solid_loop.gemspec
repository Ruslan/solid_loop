require_relative "lib/solid_loop/version"

Gem::Specification.new do |spec|
  spec.name        = "solid_loop"
  spec.version     = SolidLoop::VERSION
  spec.authors     = [ "Ruslan Mukhametov" ]
  spec.email       = [ "ruslan@devdev.sh" ]
  spec.homepage    = "https://github.com/ruslan/solid_loop"
  spec.summary     = "ActiveJob-backed infrastructure for autonomous AI agents in Rails."
  spec.description = "Infrastructure layer for running autonomous AI agents as long-lived Rails background processes (ActiveJob + PostgreSQL) using Middleware architecture and MCP tools."

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/ruslan/solid_loop"
  spec.metadata["changelog_uri"] = "https://github.com/ruslan/solid_loop/blob/main/CHANGELOG.md"

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir["{app,config,db,lib,docs}/**/*", "MIT-LICENSE", "Rakefile", "README.md", "CHANGELOG.md"]
  end

  spec.add_dependency "rails", ">= 8.1.1"
  spec.add_dependency "faraday"
  spec.add_dependency "event_stream_parser"
end
