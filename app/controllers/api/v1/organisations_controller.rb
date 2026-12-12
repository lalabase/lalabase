# frozen_string_literal: true

module Api
  module V1
    class OrganisationsController < BaseController
      # Deliberate opt-out from the Pundit tripwire: the list is doubly filtered
      # by active membership + token scope — that IS the
      # authorization of this endpoint.
      skip_after_action :verify_policy_scoped

      def index
        # The organisations the token reaches right now (token scope AND active
        # membership, or every active membership for an all-organisations token), in the
        # order of the org switcher. The reader is shared with the MCP tool list_organisations.
        rows = PersonalAccessTokens::ReachListing.new(reach: current_token.reach).organisations
        render json: { data: with_conversations_enabled(rows) }
      end

      private

      # API 1.18: conversations_enabled on every row, so a client knows where it
      # can show conversations. Since 1.27.1 it is true on every row: conversations
      # are on in every organisation, and a client that reads the field keeps
      # working. Added here and not in the shared listing: the MCP tool
      # list_organisations answers the listing's rows as they were. Whether this
      # token reads conversations there also takes every project of the
      # organisation (`scope` of the same row).
      def with_conversations_enabled(rows)
        rows.map { |row| row.merge(conversations_enabled: true) }
      end
    end
  end
end
