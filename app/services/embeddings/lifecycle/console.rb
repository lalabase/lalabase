# frozen_string_literal: true

# The only process boundary. Read one JSON object from standard input so
# offers never appear in argument lists or shell history.
module Embeddings
  class Lifecycle
    class Console
      def self.call(action:, locale:, input:, output:, extra: false)
        locale = locale.to_s
        raise ArgumentError if extra || !%w[en de].include?(locale)

        result = if action == :estimate
                   Overview.call
                 else
                   options = JSON.parse(input.read)
                   raise ArgumentError unless options.is_a?(Hash) && !options.keys.intersect?(%w[action release]) &&
                                              options.key?('organisation_id') && options.key?('operator_id')

                   Operations.call(action:, **options.symbolize_keys)
                 end
        output.puts JSON.generate(result.as_json.merge('summary' => I18n.t!("embedding_operations.#{action}", locale:)))
        0
      rescue ArgumentError, JSON::ParserError
        record_invalid(action, options) unless action == :estimate
        failure(output, locale, :invalid_arguments, 64)
      rescue Refused => e
        failure(output, locale, e.reason, e.reason == :invalid_arguments ? 64 : 1)
      rescue StandardError
        failure(output, locale, :failed, 1)
      end

      # Even a forbidden override can carry a valid receipt. Record only
      # validated identifiers and the journal's allowlist of state fields.
      def self.record_invalid(action, options)
        fields = options.is_a?(Hash) ? options : {}
        organisation_id = fields['organisation_id'] if Lifecycle.uuid?(fields['organisation_id'])
        actor_id = fields['operator_id'] if Lifecycle.uuid?(fields['operator_id'])
        if organisation_id && Operations::COMMANDS.include?(action)
          expected = supplied_order(organisation_id, fields['order'])
          actual = Store.receipt(organisation_id, expected.id) if expected && actor_id
        end
        Register.record(action: Operations::ACTIONS.include?(action) ? action : :invalid, organisation_id:, actor_id:, expected:, actual:, result: :invalid_arguments)
      end

      def self.supplied_order(organisation_id, value)
        Operations.receipt(organisation_id, value)
      rescue ArgumentError, TypeError
        nil
      end

      def self.failure(output, locale, reason, code)
        summary = I18n.t!(code == 64 ? 'embedding_operations.usage' : 'embedding_operations.refused', locale: locale == 'en' ? :en : :de)
        output.puts JSON.generate(summary:, reason:)
        code
      end
    end
  end
end
