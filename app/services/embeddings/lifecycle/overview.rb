# frozen_string_literal: true

# Read one tenant at a time. Never keep source texts or use a legacy vector
# as a credit against the cost of building the first generation.
module Embeddings
  class Lifecycle
    class Overview
      def self.call
        raise Refused, :transaction_open if ApplicationRecord.connection.transaction_open?

        Rails.logger.silence do
          ApplicationRecord.uncached do
            organisations = Organisation.order(:id).pluck(:id).filter_map do |id|
              result = snapshot(id)
              yield id if block_given?
              result
            end
            totals = organisations.group_by { |row| row.fetch(:payer) }.transform_values { |rows| summarize(rows) }
            { organisations:, totals:, excludes: %i[retries subsequent_changes unknown_prices missing_sources] }
          end
        end
      end

      def self.snapshot(id)
        ApplicationRecord.transaction(isolation: :repeatable_read) do
          ApplicationRecord.connection.execute('SET TRANSACTION READ ONLY')
          org = Organisation.find_by(id:)
          next unless org

          ActsAsTenant.with_tenant(org) { new(organisation: org).report }
        end
      end

      def self.summarize(rows)
        estimates = rows.pluck(:estimate).compact
        upper = rows.pluck(:upper).compact
        { organisations: rows.size, records: rows.sum { |row| row[:records] }, tokens: rows.sum { |row| row[:tokens] },
          known_micro_eur: estimates.presence&.sum, unknown_prices: rows.size - estimates.size,
          known_upper: upper.presence&.sum, unknown_bounds: rows.size - upper.size, incomplete: rows.count { |row| row[:incomplete] } }
      end

      def initialize(organisation:)
        @org = organisation
        @destination = Preflight::Destination.call(organisation:)
      end

      def report
        credential = @destination.credential
        check_target
        proof = Attestation.new(organisation_id: @org.id, credential_id: credential.id).current if credential
        inventory = Preflight::Inventory.new(organisation: @org, target: @destination)
        tariff = Tariff.new(credential:, operator: true, tokens_per_input: proof&.fetch('tokens_per_input'))
        result = tariff.measure(organisation: @org, target: @destination) { |batch| inventory.compare(batch) }
        result[:reasons] |= @destination.blockers
        result[:reasons] |= @destination.uncertainties.excluding(:account_unbound, :endpoint_unverified)
        result[:reasons] |= [@invalid] if @invalid
        result[:reasons] |= [@planning] if @planning
        result[:reasons] << :unbound if credential && !proof
        result[:reasons] << :invalid_model if @destination.model && !@destination.report.dig(:configured, :model)
        result[:reasons] << :own_access if @destination.kind == 'own'
        result[:reasons] << :unknown_price unless tariff.basis
        result[:estimate] = result[:upper] = nil unless payer == :operator
        blocker = search_blocker
        result.merge(organisation_id: @org.id, ai_enabled: @org.ai_enabled?, semantic: blocker.nil?, search_blocker: blocker, payer:,
                     target: @target, credential_id: credential&.id, findings: inventory.uncertainties,
                     coverage: inventory.report.slice(:legacy, :generations).transform_values { |rows| rows.map { |row| row.except(:stamp) } })
      end

      private

      # Never print editable legacy names. Even the current model has
      # to pass the same checks as a proposed generation before display.
      def check_target
        return unless @destination.kind

        store = Store.new(org: @org, authority: Authority.new, write: false, package_id: @org.ai_package_id)
        id = store.selected_package_id
        target = store.target(id)
        @target = target.to_h.slice(:provider, :model, :dims, :profile)
        store.check_model!(id, target)
        check_choice(store, id) if id
      rescue Refused => e
        @invalid = e.reason == :invalid_recipient ? :invalid_model : e.reason
      rescue ActiveRecord::Encryption::Errors::Decryption, TypeError, NoMethodError
        @invalid = :invalid_access
      end

      # A withdrawn package can still serve an existing grant, but it
      # cannot be the subject of a new plan.
      def check_choice(store, id)
        store.validate_tier!(id, store.selection_tier_key)
      rescue Refused => e
        @planning = e.reason
      end

      def payer
        return :disabled unless @org.ai_enabled?
        return :invalid if @invalid
        return :own if @destination.kind == 'own'
        return :invalid unless @destination.credential && @destination.report.dig(:configured, :model) && @destination.blockers.empty?

        :operator
      end

      # The current search may be out of quota even where an
      # operator-funded cutover is possible.
      def search_blocker
        return Lalabase::Llm::Factory.embedding_search_blocker(@org) if !Release.installed? || Store.legacy_reader?(@org.id)

        store = Store.new(org: @org, authority: Authority::Verified.new(organisation_id: @org.id), write: false)
        Resolution.new(store:).route(:reader, outlook: true).reason
      rescue Refused => e
        e.reason
      rescue ActiveRecord::Encryption::Errors::Decryption, TypeError, NoMethodError
        :invalid_access
      end
    end
  end
end
