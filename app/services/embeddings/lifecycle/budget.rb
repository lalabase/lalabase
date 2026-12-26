# frozen_string_literal: true

# Serialize a change of the installation ceiling and every operator approval
# before acquiring any tenant lock. Cancellation never increases exposure.
# Entry point: set!, check!
module Embeddings
  class Lifecycle
    module Budget
      LIABILITY = 'liability:'

      module_function

      def set!(limit)
        raise Refused, :budget unless limit.is_a?(Integer) && limit.between?(0, 2**63 - 1) && limit >= committed

        Register.write('ceiling', limit)
      end

      def check!(amount)
        ceiling = Register.read('ceiling') || raise(Refused, :no_ceiling)
        raise Refused, :ceiling if amount + committed > ceiling
      end

      # A tenant deletion cascades to its orders. Liability belongs to
      # the installation, so retain it independently of tenant lifetime.
      def track(order)
        exposure = order.state == 'aborted' ? order.reserved_units : order.limit_units
        Register.write("#{LIABILITY}#{order.id}", exposure)
      end

      def committed
        connection = ApplicationRecord.connection
        prefix = connection.quote("#{Register::PREFIX}:#{LIABILITY}")
        connection.select_value(<<~SQL).to_i
          SELECT SUM(amount) FROM (
            SELECT value::bigint AS amount FROM system_settings
            WHERE starts_with(key, #{prefix})
            UNION ALL
            SELECT CASE WHEN state = 'aborted' THEN reserved_units ELSE limit_units END
            FROM embedding_transitions AS orders
            WHERE approver_kind = 'operator' AND NOT EXISTS (
              SELECT 1 FROM system_settings WHERE key = #{prefix} || orders.id::text
            )
          ) AS liabilities
        SQL
      end
    end
  end
end
