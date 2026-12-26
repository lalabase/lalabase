# frozen_string_literal: true

# The evidence of an extraction binds its location, MIME type and checksum.
# One blob can support several files. The attachment foreign key rules out
# removing a linked blob, but a correction can invalidate all its extractions.
module EmbeddingSourceBlob
  extend ActiveSupport::Concern

  EVIDENCE = %w[content_type checksum service_name key].freeze

  included do
    EmbeddingSource::RELATIONS.each { |relation| relation_delegate_class(relation).include(Writes) }
    relation_delegate_class(ActiveRecord::Associations::CollectionProxy).include(Embeddings::SourceChanges::BulkWrites::Proxy)

    before_update do
      Embeddings::SourceChanges.current&.revise_blobs([id]) if EVIDENCE.intersect?(changed_attribute_names_to_save)
    end
  end

  def update_columns(attributes)
    session = Embeddings::SourceChanges.current
    return super unless session && persisted? && EVIDENCE.intersect?(attributes.keys.map(&:to_s))

    self.class.transaction do
      session.revise_blobs([id])
      super
    end
  end

  # update_all skips the callbacks. An upsert can identify an existing blob
  # by its key, so take the actual ids from RETURNING inside the transaction.
  module Writes
    def update_all(updates)
      session = Embeddings::SourceChanges.current
      writes = Embeddings::SourceChanges::BulkWrites
      return super unless session && EVIDENCE.intersect?(writes.changes(klass, updates).keys)

      klass.transaction do
        ids = except(:select).lock.pluck(:id)
        session.revise_blobs(ids)
        writes::UPDATE.bind_call(except(:limit, :offset, :order).where(id: ids), updates)
      end
    end

    def upsert_all(attributes, returning: nil, **options)
      session = Embeddings::SourceChanges.current
      return super unless session
      return super if options[:update_only] && !EVIDENCE.intersect?(options[:update_only].map(&:to_s))

      klass.transaction do
        fields = [:id, *Array(returning || nil)].uniq(&:to_s)
        result = super(attributes, returning: fields, **options)
        session.revise_blobs(result.pluck('id'))
        returning == false ? ActiveRecord::Result.empty : result
      end
    end
  end
end
