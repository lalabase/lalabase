# frozen_string_literal: true

module Admin
  class OrganisationsController < Admin::ApplicationController
    before_action :load_organisation, only: %i[show update panel update_settings]

    def index
      # Only totals are needed for memberships and usage. Preload the package
      # chain so resolving the chat provider costs no extra queries per row.
      @organisations = Admin::Organisation
                       .includes(ai_package: { tiers: :chat_credential })
                       .order(:created_at, :id)
      @member_counts = Admin::Membership.group(:organisation_id).count
      @ai_routing_by_org_id = @organisations.index_by(&:id)
                                            .transform_values { |org| Admin::AiRoutingSummary.for(org) }
      @ai_stats = build_ai_stats
    end

    # GET /admin/organisations/:id
    # KI-Kontingent-Pflege (S3): per-org budget/buffer overrides + Nachweis-Historie.
    def show
      load_ai_routing
    end

    def panel
      render_panel
    end

    def update_settings
      # Only the fields the operator edited are submitted by the panel.
      # Replaying a save must never invert a switch.
      fields = ::Organisation::ADMIN_QUOTA_FIELDS + ::Organisation::ADMIN_FEATURE_FLAGS
      @saved = save_settings(params.expect(organisation: fields))
      if @saved && !turbo_frame_request?
        redirect_to admin_organisations_path, notice: t('admin.organisations.directory.saved', name: @organisation.name)
      else
        render_panel(status: @saved ? :ok : :unprocessable_content)
      end
    end

    # PATCH /admin/organisations/:id
    def update
      if save_settings(params.require(:organisation).permit(*::Organisation::ADMIN_QUOTA_FIELDS))
        redirect_to admin_organisation_path(@organisation),
                    notice: t('flash.admin.organisations.quota_updated', name: @organisation.name)
      else
        load_ai_routing
        render :show, status: :unprocessable_content
      end
    end

    # GET /admin/organisations/:id/roles
    # Returns a turbo frame with role select for the given organisation.
    # Used by the admin user creation form to dynamically load roles.
    def roles
      @organisation = Admin::Organisation.find(params[:id])
      @roles = @organisation.roles.ordered_by_title

      render partial: 'admin/users/role_select', locals: { roles: @roles }
    end

    # PATCH /admin/organisations/:id/toggle_code_indexing
    # Operator switch for whether a connected repository is INDEXED at all (M10/D3).
    # It was called toggle_project_chat until step 4 of doc/projekt_chat_abbau_plan.md,
    # after the surface it was named for was gone. The admin area is beuser-gated
    # (Admin::Authentication), so org admins can't self-enable it.
    #
    # Release 2: the new column alone. Release 1 wrote both, because the read side ORed
    # them and a stale old column would have been undone by this very release. The
    # backfill has run (6 organisations, 31.08.2026), the old column is in
    # ignored_columns, and writing it now would raise.
    def toggle_code_indexing
      organisation = Admin::Organisation.find(params[:id])
      state = !organisation.code_indexing?
      organisation.update!(code_indexing_enabled: state)

      redirect_to admin_organisations_path,
                  notice: t('flash.admin.organisations.toggle_success',
                            name: organisation.name,
                            state: t(state ? 'code_indexing_on' : 'code_indexing_off',
                                     scope: 'admin.organisations.index'))
    end

    # PATCH /admin/organisations/:id/toggle_assistant
    # Operator switch for the per-org assistant (S3a, §13-2). Deliberately a
    # SEPARATE flag from code_indexing_enabled: an org may have its repositories
    # indexed without getting the assistant, and the other way round. Beuser-gated too.
    def toggle_assistant
      toggle_flag!(:assistant_enabled, label_prefix: 'assistant', flash_key: 'toggle_assistant_success')
    end

    # PATCH /admin/organisations/:id/toggle_data_import
    # Operator switch for the CodebaseHQ data import. It reads exactly one vendor's XML
    # export, so it stays off for every organisation until someone asks for it; the flag
    # is what CodebaseImportFilePolicy#import_permitted? reads.
    def toggle_data_import
      toggle_flag!(:data_import_enabled, label_prefix: 'data_import', flash_key: 'toggle_data_import_success')
    end

    private

    # The tenant root itself is independent of tenant scoping. Both views use
    # its ledger for the consumption bar and history to share one set of reads.
    def load_organisation
      @organisation = ::Organisation.find(params[:id])
      @ai_quota_ledger = @organisation.ai_quota_ledger
    end

    def render_panel(status: :ok)
      @ai_routing = Admin::AiRoutingSummary.for(@organisation)
      render :panel, formats: [:html], layout: !turbo_frame_request?, status: status
    end

    def save_settings(attributes)
      # Keep the effective budget and buffer on validation failure. Only the
      # form should display the rejected values, never the consumption bar.
      old_hard_limit = @ai_quota_ledger.hard_limit
      @organisation.assign_attributes(attributes)
      # An embedding provider that left the registry must not refuse a switch.
      return false unless written_fields_valid?(@organisation, attributes.keys, context: :admin_settings)

      @organisation.save!(validate: false)
      @ai_quota_ledger = @organisation.ai_quota_ledger
      # Raising just the buffer also lets paused embeddings resume.
      AiQuotaResumeJob.perform_later(@organisation) if @ai_quota_ledger.hard_limit > old_hard_limit && !::Embeddings::Installation.managed?(@organisation.id)
      true
    end

    # The two lanes the detail page states about this org. They are asked
    # SEPARATELY because they route separately: chat uses the selected tier or
    # the organisation’s own access, while the search lane must name the space that
    # SERVES queries — reading the configured lane would name the new provider
    # while the old one still receives every query during a staged switch.
    def load_ai_routing
      @model_overview = ::Embeddings::Installation.review(@organisation)&.overview(organisation: @organisation)
      @ai_routing = Admin::AiRoutingSummary.for(@organisation)
      @disclosure = ::Lalabase::Llm::Factory.routing_disclosure(@organisation)
    end

    # Shared body of the per-org operator switches: flip the boolean, redirect back to
    # the list, name the RESULTING state in the flash.
    def toggle_flag!(attribute, label_prefix:, flash_key:)
      organisation = Admin::Organisation.find(params[:id])
      predicate = :"#{attribute}?"
      organisation.update!(attribute => !organisation.public_send(predicate))

      state_key = organisation.public_send(predicate) ? "#{label_prefix}_on" : "#{label_prefix}_off"
      redirect_to admin_organisations_path,
                  notice: t("flash.admin.organisations.#{flash_key}",
                            name: organisation.name,
                            state: t(state_key, scope: 'admin.organisations.index'))
    end

    # Counted off the RESOLVED routing, not off has_own_ai_credentials?: the
    # predicate answers "brought a token", which lumps curated package orgs in
    # with organisations that have no working chat access.
    def build_ai_stats
      {
        sources: @ai_routing_by_org_id.values.map(&:source).tally,
        total_usage_30d: Admin::AiUsage.recent(30).sum(:tokens_used),
        total_cost_30d: Admin::AiUsage.recent(30).sum(:cost_cents)
      }
    end
  end
end
