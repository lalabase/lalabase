# frozen_string_literal: true

# Independently re-read the operator's declaration and the authenticated
# principal. No object obtained from a form can grant a command or a transfer.
# Entry point: binding, permission, price, inventory, transport_permission
module Embeddings
  class Lifecycle
    class Authority
      class Verified < Authority
        attr_reader :measurement, :action, :actor_id, :expected, :tokens

        def initialize(organisation_id:, release: Release, action: nil, actor_id: nil, expected: nil, limit: nil, worker: nil)
          super()
          @organisation_id = organisation_id
          @release = release
          @action = action
          @actor_id = actor_id
          @expected = expected
          @limit = limit
          @worker = worker
        end

        def installed? = @release.equal?(Release)

        def ensure_released!
          raise Refused, :closed unless @release.call
        end

        def binding(organisation:, package:, credential:)
          return unless organisation.id == @organisation_id && credential && package&.embedding_credential_id == credential.id

          proof = attestation(credential.id)
          return unless proof

          Binding.new(organisation.id, package.id, credential.id, proof.fetch('account_id'), proof.fetch('deployment'))
        end

        def permission(subject, action:, store: nil)
          case subject
          when Subject
            return unless subject.organisation_id == @organisation_id
            return unless principal?(store, subject.approver_kind, subject.approved_by_id)
            return if subject.approver_kind == 'user' && %w[operator cutover].include?(subject.kind)
            return if subject.approver_kind == 'operator' && subject.kind == 'selection'

            if %i[preview approve].include?(action) && subject.approver_kind == 'operator'
              return unless @actor_id == subject.approved_by_id && @action == action
              return if action == :approve && @expected != subject
            end
          when Command
            return unless command?(store, subject, action)
          when Route
            return unless subject.organisation_id == @organisation_id && subject.role == action && ROLES.include?(action)
          else
            return
          end
          planning = action == :preview && subject.is_a?(Subject) && subject.approver_kind == 'operator'
          raise Refused, :closed unless planning || @release.call

          Permission.new(subject, action)
        end

        # Explain a possible next step without issuing a command grant.
        def check_outlook!(command, store:)
          raise Refused, :closed unless @release.call
          raise Refused, :unauthorized unless principal?(store, command.actor_kind, command.actor_id)
        end

        def price(subject, action:, store:, &)
          tariff = tariff_for(subject, store)
          if %i[preview approve].include?(action)
            @measurement = tariff.measure(organisation: store.org, target: subject.target, restore: subject.restore_generation_id, &)
            @measurement = @measurement.merge(estimate: 0, upper: 0) if subject.scope == 'activate'
            return tariff.quote(@measurement, limit: @limit)
          end

          # Changes of sources after approval affect coverage, never the agreed
          # estimate or limit. The current tariff still has to match.
          row = store.pending
          Price.new(tariff.unit, row.approval.fetch('estimated_units'), row.limit_units, tariff.basis)
        end

        def tariff_for(subject, store)
          id = subject.target.recipient.fetch('credential_id')
          proof = store.attestation(id) || raise(Refused, :unknown)
          Tariff.new(credential: store.package(subject.package_id).embedding_credential, operator: subject.approver_kind == 'operator',
                     tokens_per_input: proof.fetch('tokens_per_input'))
        end

        def inventory(order, action:, store:)
          raise Refused, :unverified unless Commands::FINAL.include?(action) && order == store.pending.receipt && order.organisation_id == @organisation_id

          sources = Preflight::Sources.new(organisation: store.org, target: store.generation(store.pending), require_full_scan: true)
          digest = Digest::SHA256.new
          sources.each_batch do |batch|
            batch.each do |input|
              raise Refused, :unverified if Census::UNRESOLVED.include?(input.status)

              digest << [input.type, input.id, input.assignment, input.source_hash].to_json if input.status == :ready
            end
          end
          raise Refused, :unverified if sources.findings.keys.intersect?(Census::UNRESOLVED_FINDINGS)
          raise Refused, :unverified if sources.owners.values.any? { |counts| counts.keys.intersect?(Census::UNRESOLVED) }

          Completeness::Evidence.new(order, action, digest.hexdigest)
        end

        def transport_permission(route, outlook: false, store: nil)
          return unless @release.call && route.is_a?(Route) && !route.reason && route.organisation_id == @organisation_id

          return unless store&.org&.id == @organisation_id && store.authority.equal?(self) && ROLES.include?(route.role)

          row = route.role == :reader || !%w[building ready].include?(route.state) ? store.active : store.pending
          return unless row && row.target_generation_id == route.generation_id && store.generation(row) == route.target
          return if route.role == :build && !outlook && !(route.batch_id && @worker == Place.of(route) && @batch == route.batch_id)

          Permission.new(route, :send)
        end

        # A release grants permission to reserve and send. It cannot change
        # who owns a request already sent, its bill or the duty to pause.
        def worker?(place)
          @worker && @worker == place
        end

        def owns_reservation?(order)
          worker?(Place.for(order)) && @batch && @batch == order.inflight_batch&.fetch('id')
        end

        def dispatch!(route, count)
          ensure_released!
          return unless route.role == :build

          raise Refused, :wrong_batch unless worker?(Place.of(route)) && @batch == route.batch_id && @count == count && !@sent

          @sent = true
        end

        def received(route, tokens)
          raise Refused, :stale unless @batch && @batch == route.batch_id && @worker == Place.of(route)
          raise Refused, :unknown_usage unless tokens.is_a?(Integer) && tokens.positive?

          @tokens = tokens
        end

        def reserved(order, count:)
          raise Refused, :stale unless @worker == Place.for(order)

          @sent = false
          @count = count
          @tokens = nil
          @batch = order.inflight_batch.fetch('id')
        end

        private

        def attestation(id)
          Attestation.new(organisation_id: @organisation_id, credential_id: id).current
        end

        def command?(store, command, action)
          return false unless command.order.organisation_id == @organisation_id && principal?(store, command.actor_kind, command.actor_id)
          return true if worker?(Place.for(command.order)) && action == :reserve

          @action == action && command.order == @expected && command.actor_id == @actor_id
        end

        def principal?(store, kind, id)
          return false unless store&.org&.id == @organisation_id && store.authority.equal?(self) && %w[user operator].include?(kind)

          store.authorize_actor!(kind, id)
          true
        end
      end
    end
  end
end
