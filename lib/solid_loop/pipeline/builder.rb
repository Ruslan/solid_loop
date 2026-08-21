module SolidLoop
  class Pipeline
    class Builder
      # Raised when a positional operation names a middleware the stack does not
      # contain. Placement is the whole point of these methods, so guessing a
      # position is worse than failing: a middleware that lands before
      # AgentInitialization sees an unpopulated context, and one that lands after
      # the terminal link may never run at all. Both fail far from the typo that
      # caused them.
      class UnknownMiddleware < ArgumentError
        def initialize(target, middlewares)
          known = middlewares.map { |m| m.respond_to?(:name) ? m.name : m.inspect }
          super(<<~MSG.strip)
            #{target.inspect} is not in this middleware stack, so there is no position to insert at.
            Known middlewares, in order: #{known.join(', ')}
            If the target looks like it IS there, the stack may be holding class objects
            from an earlier code load — compare by `.equal?`, not by name.
          MSG
        end
      end

      attr_reader :middlewares

      def initialize(middlewares = [])
        @middlewares = middlewares.dup
      end

      def use(middleware)
        @middlewares << middleware
      end

      def insert_before(target, middleware)
        @middlewares.insert(index_of!(target), middleware)
      end

      def insert_after(target, middleware)
        @middlewares.insert(index_of!(target) + 1, middleware)
      end

      def replace(target, middleware)
        @middlewares[index_of!(target)] = middleware
      end

      # Lenient on purpose, unlike the positional methods above: "this middleware
      # should not run" is unambiguous whether or not it is currently present, so
      # a repeated or defensive delete is a legitimate no-op rather than a
      # mistake. Returns the removed middleware, or nil.
      def delete(target)
        @middlewares.delete(target)
      end

      private

      def index_of!(target)
        @middlewares.index(target) or raise UnknownMiddleware.new(target, @middlewares)
      end
    end
  end
end
