module SolidLoop
  class Pipeline
    class Builder
      attr_reader :middlewares

      def initialize(middlewares = [])
        @middlewares = middlewares.dup
      end

      def use(middleware)
        @middlewares << middleware
      end

      def insert_before(target, middleware)
        index = @middlewares.index(target) || 0
        @middlewares.insert(index, middleware)
      end

      def insert_after(target, middleware)
        index = @middlewares.index(target) || @middlewares.size - 1
        @middlewares.insert(index + 1, middleware)
      end

      def replace(target, middleware)
        index = @middlewares.index(target)
        if index
          @middlewares[index] = middleware
        else
          @middlewares << middleware
        end
      end

      def delete(target)
        @middlewares.delete(target)
      end
    end
  end
end
