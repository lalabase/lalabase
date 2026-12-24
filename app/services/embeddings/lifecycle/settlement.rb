# frozen_string_literal: true

# Only the holder of this exact outstanding batch can commit its usage.
# PostgreSQL keeps reservations monotone, including unused headroom.
# Entry point: reserve, finish
module Embeddings
  class Lifecycle
    class Settlement
      Provider = Data.define(:provider_name, :billing_credential)

      def initialize(store:, row:)
        @store = store
        @row = row
        @target = store.generation(row)
        @org = store.org
      end

      def reserve(count, largest:)
        raise Refused, :invalid_reservation unless count.is_a?(Integer) && count.between?(1, Shipment.room(@target))

        id = @target.recipient.fetch('credential_id')
        proof = @store.attestation(id) || raise(Refused, :unknown)
        credential = @store.package(@row.approval.fetch('package_id')).embedding_credential
        tariff = Tariff.new(credential:, operator: operator?, tokens_per_input: proof.fetch('tokens_per_input'))
        raise Refused, :price_changed unless tariff.basis == @row.approval.fetch('price_basis')

        # Require both a provider guarantee and a conservative local
        # input screen. A new or edited source may have outgrown the plan.
        raise Refused, :unbounded unless largest.is_a?(Integer) && largest.between?(1, proof.fetch('tokens_per_input'))

        amount = tariff.reservation(count)
        if !operator? && credential.included_in_quota?
          ledger = Lalabase::Llm::QuotaLedger.for(@org)
          raise Refused, :quota if amount > ledger.hard_limit - ledger.used
        end
        reference = SecureRandom.uuid
        Register.write("request:#{reference}", { rate: credential.embedding_cost_per_1m_cents, counted: credential.included_in_quota?, count:, bound: count * proof.fetch('tokens_per_input') })
        [amount, reference]
      end

      def finish(tokens:, actor_id:, manual: false)
        batch = @row.inflight_batch || raise(Refused, :wrong_batch)
        details = Register.read("request:#{batch.fetch('reference')}") || raise(Refused, :wrong_batch)
        raise Refused, :invalid_usage unless tokens.is_a?(Integer) && tokens.between?(0, details.fetch('bound'))

        amount = charge(tokens, details)
        raise Refused, :invalid_usage if amount > batch.fetch('units')

        previous = @row.receipt
        @row.update!(inflight_batch: nil)
        @row.update!(state: 'paused', reason: 'interrupted') if manual && @row.state == 'building'
        @store.audit(:settle, actor_id, previous, @row.receipt, manual:, tokens:, amount:, unit: @row.approval.fetch('unit'))
        @row.receipt
      end

      private

      def operator? = @row.approver_kind == 'operator'

      def charge(tokens, details)
        return 0 if tokens.zero?
        return (tokens * details.fetch('rate')).ceildiv(100) if operator?

        # Deleting an access nullifies its prior usage rows. A late reply
        # has the same attribution, with the original cost and credits.
        credential = AiCredential.lock('FOR KEY SHARE').find_by(id: @target.recipient.fetch('credential_id'))
        provider = Provider.new(@target.provider, credential)
        usage = Lalabase::Llm::UsageTracking.record_embedding(organisation: @org, provider:, total_tokens: tokens,
                                                              action: Tariff::INDEXING, model: @target.model, fragment_count: details.fetch('count'),
                                                              reserved_rate: details.fetch('rate'), counted: details.fetch('counted'))
        raise Refused, :booking_failed unless usage&.persisted?

        usage.credits_used
      end
    end
  end
end
