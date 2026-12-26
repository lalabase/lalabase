# frozen_string_literal: true

# A message authorizes no operation by itself. Each attempt is consumed once,
# even when the worker dies or a queue delivers the same envelope twice.
# Entry point: perform
module Embeddings
  class Lifecycle
    class OperationsJob < WorkJob
      def perform(payload)
        message = Message.parse(payload)
        # Keep local processing alive. An ordinary writer must still pass
        # its own release and access checks before any transmission.
        return super unless message.work == 'build'
        return leave(:closed) unless release.call

        @place = message.place
        org = message.organisation_id
        decision = Lifecycle.new(organisation_id: org, authority: authority(org)).resolve
        return leave(:stale) unless decision.order&.state == 'building' && Place.for(decision.order) == @place
        return leave(:activation_only) if decision.order_scope == 'activate'

        receipt = [Register::PREFIX, 'attempt', org, @place.order_id, @place.attempt].join(':')
        accepted = SystemSetting.insert({ key: receipt, value: 'started' }, unique_by: :key, returning: %w[id])
        if accepted.rows.empty?
          # The worker may still be between claiming its message and
          # taking the lock. Never compete with it for an empty batch.
          return leave(:duplicate) unless decision.order.inflight_batch

          # A live worker holds the session lock. Only a stranded batch
          # from a dead worker can be paused by a duplicate delivery.
          Claims.alone(name: ['build', org]) do
            Lifecycle.new(organisation_id: org, authority: authority(org)).interrupt(@place, :interrupted) if Store.pending_receipt(org)&.inflight_batch
          end
          return leave(:duplicate)
        end

        super
      rescue Refused => e
        # WorkJob retries only the unsent part of an ordinary change.
        # A build attempt needs an explicit resume.
        raise if e.is_a?(Deferred) && message.work != 'build'

        leave(e.reason)
      end

      private

      def release = Release

      def authority(organisation_id)
        Authority::Verified.new(organisation_id:, release:, worker: @place)
      end
    end
  end
end
