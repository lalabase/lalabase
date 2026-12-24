# frozen_string_literal: true

# Serialize a change of the installation ceiling and every operator approval
# before acquiring any tenant lock. Cancellation never increases exposure.
# Entry point: set!, check!
module Embeddings
  class Lifecycle
    module Budget
      module_function

      def set!(limit)
        raise Refused, :budget unless limit.is_a?(Integer) && limit.between?(0, 2**63 - 1) && limit >= committed

        Register.write('ceiling', limit)
      end

      def check!(amount)
        ceiling = Register.read('ceiling') || raise(Refused, :no_ceiling)
        raise Refused, :ceiling if amount + committed > ceiling
      end

      def committed
        ApplicationRecord.connection.select_value(<<~SQL).to_i
          SELECT SUM(CASE WHEN state = 'aborted' THEN reserved_units ELSE limit_units END)
          FROM embedding_transitions WHERE approver_kind = 'operator'
        SQL
      end
    end
  end
end
