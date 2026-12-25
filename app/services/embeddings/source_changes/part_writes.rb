# frozen_string_literal: true

# Relation writes to the rich text or attachment of a source bypass
# Active Record callbacks. Invalidate both sides of a reassignment.
# Entry point: update_all, delete_all, insert_all, insert_all!, upsert_all
module Embeddings
  module SourceChanges
    module PartWrites
      def update_all(updates)
        session = SourceChanges.current
        return super unless session && EmbeddingSourcePart::CONTENT.intersect?(BulkWrites.changes(klass, updates).keys)

        change_parts(session) { |scope| BulkWrites::UPDATE.bind_call(scope, updates) }
      end

      def delete_all
        session = SourceChanges.current
        return super unless session

        change_parts(session) { |scope| BulkWrites::DELETE.bind_call(scope) }
      end

      def insert_all(attributes, returning: nil, **)
        add_parts(attributes, returning) { |fields| super(attributes, returning: fields, **) }
      end

      def insert_all!(attributes, returning: nil, **)
        add_parts(attributes, returning) { |fields| super(attributes, returning: fields, **) }
      end

      def upsert_all(attributes, returning: nil, **)
        add_parts(attributes, returning) { |fields| super(attributes, returning: fields, **) }
      end

      private

      def change_parts(session)
        klass.transaction do
          rows = except(:select).lock.pluck(:id, :record_type, :record_id)
          ids = rows.map(&:first)
          result = yield except(:limit, :offset, :order).where(id: ids)
          revise_owners(session, ids, rows.map { |_, type, id| [type, id] })
          result
        end
      end

      def add_parts(attributes, returning)
        session = SourceChanges.current
        return yield(returning) unless session

        klass.transaction do
          ids = attributes.filter_map { |row| row[:id] || row['id'] }
          previous = klass.unscoped.where(id: ids).lock.pluck(:record_type, :record_id)
          result = yield([:id, *Array(returning || nil)].uniq(&:to_s))
          revise_owners(session, result.pluck('id'), previous)
          returning == false ? ActiveRecord::Result.empty : result
        end
      end

      def revise_owners(session, ids, previous)
        current = klass.unscoped.where(id: ids).pluck(:record_type, :record_id)
        session.revise_parts(previous | current, renewed: klass <= ActionText::RichText, refresh: true)
      end
    end
  end
end
