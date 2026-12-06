# frozen_string_literal: true

# Holds the file a record attaches to the limit of Lalabase::UploadLimits, for every
# writer: the forms, a maintenance task and anything that comes later. The doors refuse
# earlier and as a whole (the body limit, the check of a request's files); this is the
# floor under them, the rule a record cannot be saved past.
#
#   class TicketDocument < ApplicationRecord
#     include AttachedFileLimit
#     limits_attached_file :ticket_document_file
#
# Only the file attached in this save is measured (attachment_changes), never one that
# is already stored: a record that took a larger file before the limit existed stays
# editable. The size is the blob's, known before anything is uploaded: Active Storage
# reads an uploaded file once for its checksum when it is attached, and a signed blob id
# names a blob that already has one. A refused record is not saved, so its file is never
# copied to the storage.
#
# Where the file comes from decides which limit holds it (UploadLimits::FILE_ORIGINS): a
# person's upload unless the writer says otherwise, as the codebase import does.
module AttachedFileLimit
  extend ActiveSupport::Concern

  class_methods do
    def limits_attached_file(name)
      validate { attached_file_within_upload_limit(name) }
    end
  end

  # Set by a writer whose files are not a person's upload (:archive_import, :stock).
  attr_writer :file_origin

  def file_origin
    @file_origin || :upload
  end

  private

  def attached_file_within_upload_limit(name)
    change = attachment_changes[name.to_s]
    return unless change.is_a?(ActiveStorage::Attached::Changes::CreateOne)

    limit = Lalabase::UploadLimits.max_file_bytes(file_origin)
    blob = change.blob
    return if limit.nil? || blob.byte_size <= limit

    errors.add(name, :file_too_large, filename: blob.filename.to_s, max: Lalabase::UploadLimits.megabytes(limit),
                                      size_mb: Lalabase::UploadLimits.megabytes(blob.byte_size))
    Lalabase::UploadLimits.announce_refusal(layer: :model, reason: :file_too_large, limit: limit,
                                            byte_size: blob.byte_size, record: self.class.name)
  end
end
