require_relative "pipeline/builder"

module SolidLoop
  class Pipeline
    attr_reader :middlewares

    def initialize(middlewares = [])
      @middlewares = middlewares
    end

    def call(env)
      runner = build_runner(@middlewares.dup)
      runner.call(env)
    end

    private

    def build_runner(middlewares)
      # Base case: the innermost block does nothing (or could raise NotImplementedError if expected to be handled)
      runner = ->(env) { }

      # Wrap from inside out so the first middleware wraps the second, etc.
      middlewares.reverse_each do |middleware_class|
        next_runner = runner
        runner = ->(env) do
          # Instantiate the middleware passing the next step in the chain
          instance = middleware_class.new(next_runner)

          # We check loop_active? at every jump to short-circuit if the UI cancelled the loop
          active = env.respond_to?(:loop_active_fresh?) ? env.loop_active_fresh? : env.loop_active?
          return unless active

          instance.call(env)
        end
      end

      runner
    end
  end
end
