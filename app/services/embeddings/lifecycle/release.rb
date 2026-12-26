# frozen_string_literal: true

# One deployment decision for the entire database. An application name
# identifies a connected process, not dormant jobs, future connections or
# external writers. Those require a separate deployment confirmation.
# Entry point: installed?, call
module Embeddings
  class Lifecycle
    module Release
      MARKER = "#{Register::PREFIX}:installed".freeze

      module_function

      # Read once on boot, outside the standard index paths. Once an order
      # has been approved, loss of deployment configuration must not send
      # the organisation back to an old index.
      def installed?
        return @installed if defined?(@installed)

        @installed = Lalabase::Deployment.embedding_version.present? || SystemSetting.exists?(key: MARKER)
      end

      def remember!
        SystemSetting.insert({ key: MARKER, value: '1' }, unique_by: :key)
      end

      def call
        version = Lalabase::Deployment.embedding_version
        return false unless version && installed? && !Lalabase::Demo.enabled? && !Lalabase::Demo.marked?

        secured? && uniform?(version)
      end

      def secured?
        return false unless ActiveStorage::Blob < EmbeddingSourceBlob && protected_relations?(ActiveStorage::Blob, EmbeddingSourceBlob::Writes)

        [ActionText::RichText, ActiveStorage::Attachment].all? do |part|
          part < EmbeddingSourcePart && protected_relations?(part, SourceChanges::PartWrites)
        end && SourceChanges::Tree::NODES.each_key.all? do |name|
          model = name.constantize
          model < EmbeddingSource && protected_relations?(model, SourceChanges::BulkWrites)
        end
      end

      def protected_relations?(model, extension)
        EmbeddingSource::RELATIONS.all? { |type| model.relation_delegate_class(type) < extension } &&
          model.relation_delegate_class(ActiveRecord::Associations::CollectionProxy) < SourceChanges::BulkWrites::Proxy
      end

      # Check again under the command lock and immediately before each
      # request. PostgreSQL can cache activity for the whole transaction.
      # One client is left out by the name it announces: pg_dump only reads.
      # The nightly backup (ops/backup, another role) must not close the gate,
      # pause a build and take the semantic search away while it runs. Every
      # other unmarked session still counts, a pg_restore included.
      def uniform?(version)
        ApplicationRecord.uncached do
          connection = ApplicationRecord.connection
          connection.execute('SELECT pg_stat_clear_snapshot()')
          connection.select_value(<<~SQL.squish)
            SELECT COALESCE(bool_and(application_name IS NOT DISTINCT FROM #{connection.quote("lalabase:#{version}")}), false)
            FROM pg_stat_activity
            WHERE datname = current_database() AND (backend_type = 'client backend' OR backend_type IS NULL)
              AND COALESCE(application_name, '') <> 'pg_dump'
          SQL
        end
      end
    end
  end
end
