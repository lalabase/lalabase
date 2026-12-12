# frozen_string_literal: true

# Saves a comment and the files sent with it as one write: the post through
# Actors::SavePost, the files through Actors::SavePostDocuments, in one transaction.
# A failure of either undoes both, so a refused file never leaves a comment behind
# that the person then sends a second time. The files are checked before anything
# is written (FileUploads::Batch: how many, how large).
class PostUpdateService
  # Reuse the BaseActor::Result class for consistency
  Result = Actors::BaseActor::Result

  def self.call(ticket:, params:, current_user:, id: nil, files: nil)
    new(ticket: ticket, params: params, current_user: current_user, id: id, files: files).call
  end

  def initialize(ticket:, params:, current_user:, id: nil, files: nil)
    @ticket = ticket
    @post_params = params
    @post_id = id
    @current_user = current_user
    @files = files
  end

  def call
    # Built before the transaction: a failure still answers with the post.
    post_actor = Actors::SavePost.new(ticket: @ticket, params: @post_params, id: @post_id, current_user: @current_user)
    post = post_actor.record

    save(post_actor, post, FileUploads::Batch.call(context: :post, files: @files))
  rescue Actors::ActorError => e
    Result.new(success: false, resource: post, errors: e.messages, code: e.code)
  rescue StandardError => e
    # Error handling for unexpected errors
    # We return the post object even if it was not saved
    Result.new(
      success: false,
      resource: post,
      errors: [e.message],
      code: :internal_error,
      log_message: I18n.t('services.post_update.unexpected_error', error: e.message)
    )
  end

  private

  # Both actors join this transaction, and a failed result rolls it back with
  # ActiveRecord::Rollback. A return from inside the block commits instead: until
  # 2026-12-07 a comment whose files failed was stored without them.
  def save(post_actor, post, files)
    outcome = nil
    ActiveRecord::Base.transaction do
      outcome = post_actor.call
      outcome = Actors::SavePostDocuments.call(post: post, files: files) if outcome.success? && files.any?
      raise ActiveRecord::Rollback unless outcome.success?
    end
    outcome
  end
end
