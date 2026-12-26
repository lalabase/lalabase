# frozen_string_literal: true

# Evidence from the local extractor. Never infer it from existing fragments,
# user-supplied metadata or a plain-text column alone.
# Entry point: capture, project, verified?, forget
module Embeddings
  module Extraction
    TYPES = %w[DocumentVersion TicketDocument PostDocument].freeze
    PREFIX = 'embedding_extraction:'

    module_function

    def capture(holder, blob)
      return unless TYPES.include?(holder.class.name) && blob.checksum.present? && !blob.composed

      [blob.id, blob.content_type, blob.checksum, blob.service_name, Digest::SHA256.hexdigest(blob.key)]
    end

    # Store only a signed digest. The owner and evidence commit together,
    # before the callback that schedules work on the changed text.
    def save!(holder, source)
      holder.class.transaction do
        SourceChanges.join(holder.organisation_id)
        holder.save!
        receipt = verifier.generate(digest(holder, source))
        SystemSetting.upsert({ key: key(holder.class.name, holder.id), value: receipt }, unique_by: :key)
      end
    end

    def forget(type, ids)
      return unless TYPES.include?(type) && Installation.installed?

      SystemSetting.where(key: ids.map { |id| key(type, id) }).delete_all
    end

    def project(scope, type)
      prefix = Arel::Nodes.build_quoted(key(type.model_name, ''))
      owner_key = Arel::Nodes::NamedFunction.new('CONCAT', [prefix, type.model.arel_table[:id]])
      evidence = SystemSetting.where(SystemSetting.arel_table[:key].eq(owner_key)).select(:value)
      scope.select("(#{evidence.to_sql}) AS extraction_receipt")
    end

    def verified?(owner)
      return false unless owner.has_attribute?(:extraction_receipt) && owner.extraction_receipt.present?

      verifier.verified(owner.extraction_receipt) == digest(owner, owner.file_links.sole)
    end

    def digest(holder, source)
      Digest::SHA256.hexdigest([holder.organisation_id, holder.class.name, holder.id, source,
                                ContentEmbedding.source_hash_for(holder.plain_text_version)].to_json)
    end

    # The one attachment of a carrier that Preflight::Files reads as its file.
    def attachment_name(type) = "#{type.underscore}_file"

    def key(type, id) = "#{PREFIX}#{type}:#{id}"
    def verifier = Rails.application.message_verifier('embedding-file-extraction')
  end
end
