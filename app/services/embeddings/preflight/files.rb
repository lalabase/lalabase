# frozen_string_literal: true

# Read only attachment metadata. A blob row cannot prove that the file still exists.
# Entry point: with_metadata, check
module Embeddings
  module Preflight
    module Files
      module_function

      # has_one_attached can have two links to different blobs in damaged data.
      # Project only the fields needed for comparison, never the name or key.
      def with_metadata(scope, type)
        fields = 'active_storage_blobs.id, active_storage_blobs.content_type, active_storage_blobs.checksum'
        if Installation.installed?
          scope = Extraction.project(scope, type)
          fields += ", active_storage_blobs.service_name, encode(sha256(convert_to(active_storage_blobs.key, 'UTF8')), 'hex')"
        end
        attachment = ActiveStorage::Attachment.where(record_type: type.model_name, name: Extraction.attachment_name(type.model_name))
                                              .where(ActiveStorage::Attachment.arel_table[:record_id].eq(type.model.arel_table[:id]))
                                              .left_joins(:blob)
                                              .select("jsonb_agg(jsonb_build_array(#{fields}))")
        scope.select("(#{attachment.to_sql}) AS file_links")
      end

      def check(owner, link, findings, cuts, require_extraction: false)
        return %i[unknown missing_file] unless owner.file_links&.one?

        id, mime, checksum = owner.file_links.first
        return %i[unknown missing_file] unless id

        link[:blob_id] = id
        findings[:file_storage_unverified] += 1
        raw = owner.plain_text_version
        return %i[unknown file_text_unverified] if mime.blank?

        status = ExtractPlainTextProcessingService.text_status(raw, mime)
        return empty_file(owner, findings, :unsupported) if status == 'unsupported'
        return %i[repair unavailable] if status == 'unavailable'
        return %i[unknown file_text_unverified] if status == 'empty' && owner.plain_text_word_count&.positive?

        # Byte-preserving text has a direct check. Transformed text needs
        # independent evidence from the extraction that produced it.
        plain = ExtractPlainTextProcessingService::SUPPORTED_CONTENT_TYPES[mime] == :extract_text_from_text_file
        exact = plain && checksum == ActiveStorage.checksum_implementation.base64digest(raw)
        # Only the historical report accepts an unconfirmed empty mirror.
        # An estimate must distinguish missing evidence from zero cost.
        legacy_empty = !require_extraction && !plain && status == 'empty' && !Installation.installed?
        return %i[unknown file_text_unverified] unless exact || legacy_empty || Extraction.verified?(owner)

        return empty_file(owner, findings, :empty_file) if status == 'empty'
        return %i[excluded not_released] unless owner.opted_in

        FragmentCheck.call(owner:, cuts:)
      end

      def empty_file(owner, findings, reason)
        return [:empty, reason] if owner.fragments.empty?

        findings[reason] += 1
        %i[repair stale_fragments]
      end
    end
  end
end
