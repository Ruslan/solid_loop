module SolidLoop
  module Admin
    class BaseQuery
      attr_reader :params, :scope

      def initialize(params, scope:)
        @params = params
        @scope = scope
      end

      def call
        scope
      end

      private

      def present_param(key)
        value = params[key]
        value.is_a?(String) ? value.strip.presence : value.presence
      end
    end
  end
end
