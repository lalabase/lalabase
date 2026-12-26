# frozen_string_literal: true

# Local control records. Only the current pointers are replaced. Each decision
# has its own immutable journal entry, committed with the operation it records.
# Entry point: read, write, record, lock!
module Embeddings
  class Lifecycle
    module Register
      PREFIX = 'embedding_operations'

      module_function

      def lock!
        ApplicationRecord.connection.execute("SELECT pg_advisory_xact_lock(hashtextextended('embedding_operations', 0))")
      end

      def read(key)
        value = SystemSetting.where(key: "#{PREFIX}:#{key}").pick(:value)
        JSON.parse(value) if value
      end

      def write(key, value)
        SystemSetting.upsert({ key: "#{PREFIX}:#{key}", data_type: 'json', value: value.to_json }, unique_by: :key)
      end

      def record(action:, organisation_id:, actor_id:, result:, expected: nil, actual: nil, **facts)
        entry = { action:, organisation_id:, actor_id:, result:, expected: state(expected), actual: state(actual), **facts }
        SystemSetting.create!(key: "#{PREFIX}:event:#{SecureRandom.uuid}", data_type: 'json', value: entry.compact.to_json)
      end

      def state(order)
        return unless order.is_a?(Order) && Lifecycle.uuid?(order.id)

        # A refused receipt may contain arbitrary text. Only copy validated
        # identifiers, known states and numeric counters into the journal.
        return unless (Store::RUNNING + %w[aborted completed]).include?(order.state)
        return unless [order.attempt, order.reserved_units, order.limit_units].all? { |n| n.is_a?(Integer) && n.between?(0, 2**63 - 1) }

        batch = order.inflight_batch['id'] if order.inflight_batch.is_a?(Hash)
        { id: order.id, attempt: order.attempt, state: order.state, reserved: order.reserved_units,
          limit: order.limit_units, batch: (batch if Lifecycle.uuid?(batch)) }.compact
      end
    end
  end
end
