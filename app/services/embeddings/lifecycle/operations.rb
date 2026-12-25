# frozen_string_literal: true

# Local maintenance, one explicit operator and one organisation per command.
# Offers travel encrypted. Only a start or a resume can put work in the queue.
module Embeddings
  class Lifecycle
    class Operations
      PURPOSE = 'embedding-operations'
      ACTIONS = %i[inspect_access declare confirm revoke ceiling plan approve start pause resume settle ready complete abort status].freeze
      COMMANDS = %i[start pause resume settle ready complete abort].freeze
      DECLARATION = %i[credential_id deployment revision previous_id tokens_per_input].freeze
      ACCESS_FIELDS = { declare: DECLARATION, confirm: DECLARATION + %i[account_id same_account],
                        revoke: %i[credential_id account_id previous_id] }.freeze
      CHECKS = %w[session_affinity demo_reset document_numbering bulk_attachments bulk_rich_text].freeze

      def self.call(**) = new(**).call

      def self.receipt(organisation_id, order)
        order = Order.new(**order.symbolize_keys) if order.is_a?(Hash)
        order if order.is_a?(Order) && order.organisation_id == organisation_id
      end

      def initialize(action:, organisation_id:, operator_id:, release: Release, **params)
        @action = action
        @organisation_id = organisation_id
        @operator_id = operator_id
        @release = release
        @params = params
      end

      def call
        raise Refused, :transaction_open if ApplicationRecord.connection.transaction_open?

        Rails.logger.silence { ApplicationRecord.uncached { perform } }
      rescue Refused => e
        refusal(e.reason)
        raise
      rescue KeyError, ArgumentError, TypeError, ActiveSupport::MessageEncryptor::InvalidMessage
        refusal(:invalid_arguments)
        raise Refused.new(:invalid_arguments), cause: nil
      rescue StandardError
        refusal(:failed)
        raise Refused.new(:failed), cause: nil
      end

      private

      def perform
        raise Refused, :invalid_arguments unless ACTIONS.include?(@action)
        raise Refused, :invalid_organisation unless Lifecycle.uuid?(@organisation_id)
        raise Refused, :unauthorized unless Lifecycle.uuid?(@operator_id)

        @expected = Operations.receipt(@organisation_id, @params.fetch(:order)) || raise(Refused, :stale) if COMMANDS.include?(@action)
        @operator = Beuser.find_by(id: @operator_id)
        raise Refused, :unauthorized unless @operator&.active_admin?
        raise Refused, :invalid_organisation unless Organisation.exists?(id: @organisation_id)

        raise Refused, :invalid_arguments if @action == :inspect_access && @params.keys != [:credential_id]
        raise Refused, :invalid_arguments if @action == :ceiling && @params.keys != [:limit]
        raise Refused, :invalid_arguments if @action == :status && @params.any?

        case @action
        when :inspect_access then attestation.describe.tap { |facts| record(credential_id: facts[:credential_id]) }
        when :declare, :confirm, :revoke, :ceiling then configure
        when :plan then plan(**@params)
        when :approve then approve(**@params)
        when :status then status.tap { |report| record(actual: report[:order]) }
        when *COMMANDS then command(order: @expected, **@params.except(:order))
        end
      end

      def configure
        ApplicationRecord.transaction do
          Register.lock!
          Organisation.lock.find(@organisation_id)
          raise Refused, :unauthorized unless Beuser.lock('FOR SHARE').find_by(id: @operator_id)&.active_admin?

          if @action == :ceiling
            Budget.set!(@params.fetch(:limit))
            record(limit: @params.fetch(:limit))
            @params.slice(:limit)
          else
            fields = ACCESS_FIELDS.fetch(@action)
            raise Refused, :invalid_arguments unless (@params.keys - fields).empty?

            proof = attestation.change(**@params.except(:credential_id), action: @action, actor_id: @operator_id)
            record(proof:)
            proof.symbolize_keys.slice(:account_id, :credential_id, :id, :revoked)
          end
        end
      end

      def attestation
        Attestation.new(organisation_id: @organisation_id, credential_id: @params.fetch(:credential_id))
      end

      def lifecycle(action: @action, **options)
        @authority = Authority::Verified.new(organisation_id: @organisation_id, actor_id: @operator_id, action:, release: @release, **options)
        Lifecycle.new(organisation_id: @organisation_id, authority: @authority)
      end

      def plan(package_id:, tier_key:, kind:, limit:, keep_source: true, scope: 'full', restore_activation_id: nil, restore_generation_id: nil)
        raise Refused, :own_access if package_id.nil?
        raise Refused, :invalid_arguments unless Lifecycle.uuid?(package_id) && limit.is_a?(Integer)

        offer = lifecycle(action: :preview, limit:).preview(actor: @operator, kind:, package_id:, tier_key:, keep_source:, scope:,
                                                            restore_activation_id:, restore_generation_id:)
        record(unit: offer.price.unit, estimated: offer.price.estimated_units, limit: offer.price.limit_units)
        target = offer.subject.target
        { offer: vault.encrypt_and_sign(offer.to_json, purpose:), price: offer.price, volume: @authority.measurement,
          target: target.to_h.except(:recipient).merge(credential_id: target.recipient['credential_id']),
          recipient: offer.subject.target.recipient.slice('region', 'project_id', 'location', 'endpoint'),
          prerequisites: CHECKS, released: @release.call }
      end

      def approve(offer:)
        plain = vault.decrypt_and_verify(offer, purpose:) if offer.is_a?(String)
        raise Refused, :invalid_offer unless plain

        proposal = Offer.from_json(plain)
        @proposal_id = proposal.id if proposal.subject.organisation_id == @organisation_id && Lifecycle.uuid?(proposal.id)
        order = lifecycle(expected: proposal.subject, limit: proposal.price.limit_units).approve(offer: proposal, actor: @operator)
        { order: }
      end

      def status
        lifecycle.operating_status
      end

      def command(order:, reason: nil, batch_id: nil, tokens: nil)
        with_reason = %i[pause abort].include?(@action)
        raise Refused, :invalid_arguments if with_reason ? !Commands::REASONS.include?(reason) : !reason.nil?
        raise Refused, :invalid_arguments if @action != :settle && (batch_id || tokens)
        raise Refused, :invalid_arguments if @action == :settle && !(Lifecycle.uuid?(batch_id) && tokens.is_a?(Integer))

        executor = lifecycle(expected: order)
        result = if @action == :settle
                   Claims.alone(name: ['build', @organisation_id]) do
                     executor.execute(:settle, actor: @operator, order:, batch_id:, units: tokens)
                   end
                 else
                   executor.execute(@action, actor: @operator, order:, reason:)
                 end
        if %i[start resume].include?(@action)
          current = executor.resolve
          spent = result.reserved_units.positive? && result.reserved_units == result.limit_units
          OperationsJob.build(result) if current.order == result && current.order_scope != 'activate' && !spent
        end
        { order: result }
      end

      def record(**facts)
        Register.record(action: @action, organisation_id: @organisation_id, actor_id: @operator_id, result: :ok, **facts)
      end

      def refusal(reason)
        return if ApplicationRecord.connection.transaction_open?

        org = @organisation_id if Lifecycle.uuid?(@organisation_id)
        actor = @operator_id if Lifecycle.uuid?(@operator_id)
        if org && actor && (@expected || @operator&.active_admin?)
          # A repeated approval may refer to a completed order. Never
          # attribute it to a newer order that happens to be pending.
          if @action == :approve
            actual = Store.receipt(org, @proposal_id) if @proposal_id
          else
            actual = @expected ? Store.receipt(org, @expected.id) : Store.pending_receipt(org)
          end
        end
        Register.record(action: ACTIONS.include?(@action) ? @action : :invalid, organisation_id: org, actor_id: actor,
                        result: reason, expected: @expected, actual:, order_id: @proposal_id)
      end

      def purpose = [PURPOSE, @organisation_id, @operator_id].join('/')

      def vault
        key = Rails.application.key_generator.generate_key(PURPOSE, ActiveSupport::MessageEncryptor.key_len)
        ActiveSupport::MessageEncryptor.new(key, serializer: JSON, url_safe: true)
      end
    end
  end
end
