# frozen_string_literal: true

namespace :embeddings do
  namespace :operations do
    %i[estimate inspect_access declare confirm revoke ceiling plan approve start pause resume settle ready complete abort status].each do |action|
      desc "Search generation maintenance, #{action} (one JSON object on stdin, LOCALE=de|en)"
      task action => :environment do |_, args|
        exit 64 if args.extras.any?

        code = Embeddings::Lifecycle::Console.call(action:, locale: ENV.fetch('LOCALE', I18n.locale.to_s), input: $stdin, output: $stdout)
        exit code unless code.zero?
      end
    end
  end
end
