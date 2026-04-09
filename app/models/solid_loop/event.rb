module SolidLoop
  class Event < ApplicationRecord
    belongs_to :loop, class_name: "SolidLoop::Loop"
    belongs_to :eventable, polymorphic: true
  end
end
