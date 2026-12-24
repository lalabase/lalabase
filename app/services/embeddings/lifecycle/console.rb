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
        unless action == :estimate
          Register.record(action: Operations::ACTIONS.include?(action) ? action : :invalid, organisation_id: nil, actor_id: nil, result: :invalid_arguments)
        end
        failure(output, locale, :invalid_arguments, 64)
      rescue Refused => e
        failure(output, locale, e.reason, e.reason == :invalid_arguments ? 64 : 1)
      rescue StandardError
        failure(output, locale, :failed, 1)
      end

      def self.failure(output, locale, reason, code)
        summary = I18n.t!(code == 64 ? 'embedding_operations.usage' : 'embedding_operations.refused', locale: locale == 'en' ? :en : :de)
        output.puts JSON.generate(summary:, reason:)
        code
      end
    end
  end
end
