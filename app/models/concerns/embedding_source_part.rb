# frozen_string_literal: true

# The formatted text and the file of a source stand in tables of their own.
# Attached to ActionText::RichText and ActiveStorage::Attachment in
# config/initializers/embedding_source_parts.rb, so a change there is answered
# like one of the record itself (EmbeddingSource). Without somebody who takes
# part, none of this runs a statement.
module EmbeddingSourcePart
  extend ActiveSupport::Concern

  included do
    EmbeddingSource::RELATIONS.each { |relation| relation_delegate_class(relation).include(Embeddings::SourceChanges::PartWrites) }
    relation_delegate_class(ActiveRecord::Associations::CollectionProxy).include(Embeddings::SourceChanges::BulkWrites::Proxy)

    before_save :revise_embedding_source, prepend: true
    before_destroy :revise_embedding_source, prepend: true
    after_save :refresh_direct_text
    after_destroy :refresh_direct_text
  end

  # The columns that say which text or file belongs to which record.
  CONTENT = %w[body blob_id record_type record_id name].freeze

  # An autosave already has the carrier's validated plain text.
  def with_plain_text_mirror
    @mirrored = true
    yield
  ensure
    @mirrored = false
  end

  def update_columns(attributes)
    session = Embeddings::SourceChanges.current
    return super unless session && persisted? && CONTENT.intersect?(attributes.keys.map(&:to_s))

    self.class.transaction do
      previous = [record_type_in_database, record_id_in_database]
      revise_embedding_source
      super.tap { session.revise_parts([previous, [record_type, record_id]], renewed: is_a?(ActionText::RichText), refresh: true) }
    end
  end

  def delete
    session = Embeddings::SourceChanges.current
    return super unless session && persisted?

    self.class.transaction do
      revise_embedding_source
      super.tap { session.revise_parts([[record_type, record_id]], renewed: true, refresh: true) if is_a?(ActionText::RichText) }
    end
  end

  private

  def refresh_direct_text
    return if @mirrored || !is_a?(ActionText::RichText)

    session = Embeddings::SourceChanges.current
    return unless session && (destroyed? || CONTENT.intersect?(saved_changes.keys))

    owners = [[record_type, record_id]]
    owners << [record_type_before_last_save, record_id_before_last_save] unless destroyed?
    session.refresh_mirrors(owners.uniq)
  end

  def revise_embedding_source
    session = Embeddings::SourceChanges.current
    return unless session

    owners = [[record_type, record_id], [record_type_in_database, record_id_in_database]]
    session.revise_parts(owners.uniq, renewed: is_a?(ActionText::RichText))
  end
end
