# frozen_string_literal: true

module Lalabase
  module PluginApi
    module Internal
      # How a check ends a registration: with a Rejection that names the violation.
      module Rejecting
        private

        def reject(code, reason) = raise(Rejection.new(code, reason))
      end
    end
  end
end
