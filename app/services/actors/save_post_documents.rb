# frozen_string_literal: true

# app/services/actors/save_post_documents.rb
#
# Stores the files of a comment, one PostDocument each, and schedules their
# processing. Called by PostUpdateService inside the transaction of the post, after
# FileUploads::Batch has checked the files: create! raises for a file its model
# refuses, so the files are stored all or none, and the post with them.

module Actors
  class SavePostDocuments < BaseActor
    def initialize(post:, files:)
      super()
      @post = post
      @files = files
      @new_post_documents = []
    end

    # The batch has no single primary document, so we surface the parent post
    # rather than the (now resolved) post_documents collection.
    def record
      @post
    end

    def perform
      @new_post_documents = @files.compact_blank.map do |file|
        PostDocument.create!(post: @post, post_document_file: file)
      end
    end

    def enqueue_jobs
      @new_post_documents.each do |post_document|
        enqueue_after_commit { PostDocumentProcessingJob.perform_later(post_document) }
      end
    end
  end
end
