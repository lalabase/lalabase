# frozen_string_literal: true

# Manual retries for unfinished content processing on an existing index.
# A page cannot start a build or redirect old work to another activation.
# Entry point: receipt, call
module Embeddings
  class Lifecycle
    class CatchUp
      def initialize(organisation:, user:, authority:)
        @org = organisation
        @user = user
        @authority = authority
        @lifecycle = Lifecycle.new(organisation_id: organisation.id, authority:)
      end

      def receipt
        address = current
        verifier.generate(address) if address
      end

      def call(token)
        address = current
        return { success: false, error: I18n.t('views.organisations.ai_overview.model_change.refresh') } if !address || !token.is_a?(String) || verifier.verified(token) != address

        count = ActsAsTenant.with_tenant(@org) do
          PendingEmbeddings.relations_by_model.sum do |type, relation|
            total = 0
            relation.in_batches do |batch|
              ids = batch.ids
              Dispatch.call(organisation_id: @org.id, authority: @authority, jobs: OperationsJob, place: @place, sources: { type.name => ids })
              total += ids.size
            end
            total
          end
        end
        { success: true, total_jobs: count }
      end

      private

      def current
        return unless AiSyncStatusPolicy.new(@user, @org).reprocess_embeddings?

        decision = @lifecycle.resolve(outlook: true)
        route = decision.outlook.fetch(:writer)
        return if route.reason || decision.gap || !decision.activation_id

        @place = Place.of(route)
        return if @place.order_id

        [@user.id, @org.id, @place.activation_id, @place.generation_id, route.history_size, route.order_id]
      end

      def verifier = Rails.application.message_verifier('embedding-catch-up')
    end
  end
end
