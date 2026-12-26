# frozen_string_literal: true

# Decide which generation may serve and serialize explicit changes for one tenant.
# Entry point: resolve, status, appraise, moves?, preview, approve, execute, embed, current?, read, commit, discard
module Embeddings
  # Internal only. Reads use a fresh snapshot. Each command owns its commit,
  # including the deferred predecessor check. Never wrap transport in either.
  class Lifecycle
    class Refused < StandardError
      def reason = message.to_sym
    end

    # Nothing left this process. The same work may be tried again later.
    class Deferred < Refused; end

    Subject = Data.define(:organisation_id, :from_activation_id, :kind, :approver_kind, :approved_by_id, :package_id,
                          :target, :tariff, :scope, :keep_source, :restore_activation_id, :restore_generation_id)
    Command = Data.define(:order, :actor_kind, :actor_id, :reason, :units, :batch_id)
    Offer = Data.define(:id, :subject, :tier_key, :selection, :history_size, :price, :seal) do
      # An offer that was away and came back. Whether it is still the one that
      # was made is for its seal to say, which is taken over what is built here.
      def self.from_json(text)
        parts = JSON.parse(text).symbolize_keys
        subject = parts.fetch(:subject).symbolize_keys
        target = Target.new(**subject.fetch(:target).symbolize_keys)
        new(**parts, subject: Subject.new(**subject, target:), price: Authority::Price.new(**parts.fetch(:price).symbolize_keys))
      rescue JSON::ParserError, KeyError, ArgumentError, NoMethodError
        raise Refused.new(:invalid_offer), cause: nil
      end
    end
    Route = Data.define(:organisation_id, :role, :activation_id, :generation_id, :target, :package_id,
                        :order_id, :attempt, :state, :history_size, :started_orders, :batch_id, :reason) do
      # An approval alone does not change either end of a paid transfer.
      # Keep the number of started orders in the comparison so even a start
      # and cancellation entirely within one request invalidate the answer.
      def same_active_service?(other)
        # An already paid reader follows the same authorised source when
        # its separate build pauses or finishes checking the same attempt.
        return true if role == :reader && with(state: other.state) == other

        return false unless [nil, 'approved'].include?(state) && [nil, 'approved'].include?(other.state)

        with(order_id: other.order_id, attempt: other.attempt, state: other.state, history_size: other.history_size) == other
      end
    end
    # What a piece of work was meant for. A return to an earlier generation is
    # another activation, a start over is another attempt.
    Place = Data.define(:activation_id, :generation_id, :order_id, :attempt) do
      # An order that is merely approved is no place yet.
      def self.of(route)
        place = new(**route.to_h.slice(*members))
        route.state == 'approved' ? place.with(order_id: nil, attempt: nil) : place
      end

      # The build an order asks for.
      def self.for(order)
        new(activation_id: order.from_activation_id, generation_id: order.target_generation_id, order_id: order.id, attempt: order.attempt)
      end
    end
    # outlook: where it was asked for, each way as a page has to show it: closed where
    # a transfer would be refused although the way is open, and as it is once a
    # request that is under way was answered. It opens nothing.
    Decision = Data.define(:activation_id, :active, :proposal, :proposal_error, :recipient_change, :order,
                           :approved, :reader, :writer, :build, :action, :gap, :outlook, :order_scope, :recipients, :selected_package_id, :ai_enabled)
    # A request left this process and brought nothing to work with.
    UNANSWERED = %i[transport_error invalid_answer].freeze
    # The adapters a generation may be sent through. Another one joins by name.
    ADAPTERS = [AiCredential::PROVIDER_OPENAI, AiCredential::PROVIDER_OPENAI_COMPATIBLE, AiCredential::PROVIDER_GOOGLE].freeze
    ROLES = %i[reader writer build].freeze
    TRANSFERS = %i[writer build].freeze
    Order = Data.define(:organisation_id, :id, :from_activation_id, :target_generation_id, :state, :attempt,
                        :reserved_units, :limit_units, :inflight_batch, :reason)

    def initialize(organisation_id:, authority: Authority.new)
      raise Refused, :invalid_organisation unless Lifecycle.uuid?(organisation_id)
      raise Refused, :missing_authority unless authority.is_a?(Authority)

      @organisation_id = organisation_id
      @authority = authority
      @service_accounts = {}
      @paid = ObjectSpace::WeakMap.new
    end

    # The Google tokens this object was given, for the factory alone. Whether
    # they may be used is asked in front of each request all the same.
    attr_reader :service_accounts

    def inspect = "#<#{self.class.name}>"

    def self.uuid?(value)
      value.is_a?(String) && Preflight::Recipient::UUID.match?(value)
    end

    def preview(**options)
      snapshot(**options.slice(:package_id, :tier_key)) { |store| Commands.new(store:).preview(**options) }
    end

    def approve(offer:, actor:, disclosure: nil)
      raise Refused, :invalid_offer unless offer.is_a?(Offer) && offer.subject.is_a?(Subject)

      snapshot(write: :shared, ceiling: offer.subject.approver_kind == 'operator', package_id: offer.subject.package_id, tier_key: offer.tier_key) do |store|
        Commands.new(store:).approve(offer:, actor:, disclosure:)
      end
    end

    # The two final steps compare the whole stock twice: once beforehand, so
    # that a visible gap never holds up a change, and once alone, right in
    # front of the transition that relies on it. The second look reads every row
    # again and cuts only the texts that are new to it.
    def execute(action, actor:, order:, **options)
      final = Commands::FINAL.include?(action)
      cuts = Preflight::Cuts.new if final
      snapshot { |store| Commands.new(store:, cuts:).rehearse(action, actor:, order:) } if final
      snapshot(write: final ? :exclusive : :shared) { |store| Commands.new(store:, cuts:).execute(action, actor:, order:, **options) }
    end

    def resolve(outlook: false)
      snapshot { |store| Resolution.new(store:).decision(outlook:) }
    end

    # What stands and what would answer. Looking changes nothing.
    def status
      snapshot { |store| Status.new(store:).report }
    end

    # Local disclosure before AI opt-in. Unlike resolve this grants no
    # access. It only names recipients whose bindings can be proved now.
    def recipients
      snapshot do |store|
        pending = store.pending unless store.pending&.state == 'approved'
        reader = store.active unless pending && !pending.approval.fetch('keep_source')
        writer = pending || store.active
        writer = nil if pending && (pending.state == 'paused' || pending.approval.fetch('scope') == 'activate')
        { search: reader, indexing: writer }.transform_values { |row| destination(store, row) if row }.compact
      end
    end

    # The receipt, outstanding requests and liabilities must agree even
    # when a request settles during a long count.
    def operating_status
      snapshot do |store|
        report = Status.new(store:).report
        report.to_h.merge(unsettled: Store.unsettled(@organisation_id), ceiling: Register.read('ceiling'), committed: Budget.committed)
      end
    end

    # What approving a choice would mean. Nothing is written, sent or put into
    # the queue, whatever the answer is.
    def appraise(actor:, package_id:)
      snapshot(package_id:) { |store| Appraisal.new(store:).report(actor:, package_id:) }
    end

    # Called only by the ordinary package actor after it locked the organisation.
    # An activation and the package write cannot pass each other under that lock.
    def selection_params(locked_organisation:, package_id:)
      raise Refused, :invalid_organisation unless locked_organisation.id == @organisation_id && ApplicationRecord.connection.transaction_open?

      ApplicationRecord.uncached do
        store = Store.new(org: locked_organisation, authority: @authority, write: true, package_id:)
        Appraisal.new(store:).selection_params(package_id)
      end
    end

    # Whether a choice would move the search, see Appraisal.
    def moves?(package_id:)
      snapshot(package_id:) { |store| Appraisal.new(store:).moves?(package_id) }
    end

    # Removes the vectors of one generation that was cancelled, in slices so
    # that a large stock does not hold up the changes of the sources.
    # @return [Integer] rows removed
    def discard(generation_id:)
      removed = 0
      loop do
        slice = snapshot(write: :exclusive) { |store| Retention.new(store:).discard(generation_id) }
        removed += slice
        return removed if slice < Retention::SLICE
      end
    end

    # Where a change is written, whether or not the way there is open now.
    def place
      snapshot { |store| Resolution.new(store:).place }
    end

    # The one way to send while a reservation is outstanding. The ordinary
    # routes stay closed until that very batch is settled.
    def reserved_route(order)
      snapshot do |store|
        raise Refused, :stale unless order.is_a?(Order) && store.pending&.receipt == order && order.inflight_batch

        route = Resolution.new(store:).route(:build, batch: order.inflight_batch.fetch('id'))
        raise Refused, route.reason if route.reason

        route
      end
    end

    # One consistent look for a route that is still the current one. No
    # transfer is involved, so no permission to send is asked.
    def read(route, before_send: false)
      snapshot(paid: !before_send && @paid.key?(route)) do |store|
        confirm!(store, route, before_send:)
        yield store
      end
    end

    # Store what an answer brought. The checks in front of the request cannot
    # speak for the moment of the commit, so the route is resolved again here,
    # alone with the sources of the organisation.
    def commit(route)
      snapshot(write: :exclusive, paid: @paid.key?(route)) do |store|
        raise Refused, :stale unless TRANSFERS.include?(confirm!(store, route).role)

        yield store
      end
    end

    Result = Data.define(:route, :vectors, :total_tokens)

    # The block is the caller's own last question. It is asked in front of each
    # physical request, in the look at the database that confirmed the route.
    def embed(route:, input:, session_check: nil, dispatched: nil, &)
      result = Lalabase::Llm::Factory.embed_generation(self, route:, input:, session_check:, dispatched:, &)
      Result.new(route, result.fetch(:embeddings), result.fetch(:total_tokens))
    end

    # Used only by the factory, before building the client and again inside
    # the adapter guard. The block must finish before the HTTP request.
    def with_transport_access(route, final: false)
      # Serialise the final decision with withdrawal: every command that
      # withdraws access locks the organisation row. Hold these locks for the
      # local checks only. The caller cannot dispatch before commit.
      lock = barrier_for(route) if final && verified?
      snapshot(write: lock) do |store|
        live = confirm!(store, route, before_send: true)
        store.check_delivery!(live)
        yield store.org, store.package(live.package_id) if block_given?
        store.check_consent!(store.pending, refresh: true) if final && live.role != :reader && live.generation_id == store.pending&.target_generation_id
        nil
      end
    end

    # A provider built before the first activation still holds its own
    # credentials. Check them under the same locks as the live grant.
    def legacy_dispatch?(reader:, rollback:)
      return false if rollback

      snapshot(write: reader ? :briefly_shared : :exclusive) do |store|
        yield(store.org) && store.legacy_access?(reader:)
      end
    end

    # Local persistence only. The caller has already checked the provider
    # that sent the request. Recheck the original binding under the lock
    # protecting the source and the organisation, immediately before saving.
    def store_standard(provider)
      snapshot(write: :exclusive) do |store|
        yield lambda {
          raise Refused, :closed unless store.verified? && store.org.ai_enabled? && store.legacy_access?(reader: false)
          raise Refused, :source_withdrawn unless provider.embedding_source_allowed?(store.org)
        }
      end
    end

    def dispatch!(route, count)
      @authority.dispatch!(route, count) if verified?
    end

    # The standard document processor meters a whole run, including any
    # paid prefix on failure. Project indexing has no separate usage row.
    def writing(type, ids:)
      @document = type == 'Fragment'
      @subject = owner_of(ids) if @document && verified?
      @inputs = @tokens = 0
      yield
    ensure
      record_usage(@provider, @model, Tariff::INDEXING, @tokens, @inputs) if @document && @inputs.positive?
      @provider = @model = @document = @subject = nil
    end

    # Called once per physical response, including paid invalid answers.
    # A build carries its usage to the atomic settlement. Ordinary work uses
    # the same usage writer as the standard index, on the access that served it.
    def received(route, provider, tokens, count)
      return unless verified?
      return @authority.received(route, tokens) if route.role == :build

      if route.role == :reader
        record_usage(provider, route.target.model, Tariff::REGISTRY::SEMANTIC_SEARCH, tokens, count)
        # Only the query that paid the last credit can use that answer.
        @paid[route] = true
      elsif route.role == :writer
        # The exact route object acknowledges only this response. A concurrent
        # build can reserve other inputs between dispatch and storage.
        @paid[route] = true
        return unless @document

        @provider ||= provider
        @model ||= route.target.model
        @inputs += count
        @tokens += tokens.to_i
      end
    end

    # A known answer after a withdrawal still costs money. It confers no
    # authority to store a vector, resume the attempt or start another one.
    def finish_request(order, tokens: @authority.tokens)
      snapshot(write: :shared) do |store|
        row = store.settleable(order.id)
        raise Refused, :wrong_batch unless store.verified? && @authority.owns_reservation?(order)
        raise Refused, :wrong_batch unless row&.inflight_batch && row.inflight_batch == order.inflight_batch

        Settlement.new(store:, row:).finish(tokens:, actor_id: row.approved_by_id)
      end
    end

    def interrupt(place, reason)
      snapshot(write: :shared) do |store|
        row = store.pending
        next unless store.verified? && @authority.worker?(place) && row&.state == 'building' && Place.for(row.receipt) == place

        before = row.receipt
        cause = %i[budget quota].include?(reason) ? reason.to_s : 'interrupted'
        row.update!(state: 'paused', reason: cause)
        store.audit(:pause, row.approved_by_id, before, row.receipt, reason: cause)
      end
    end

    def current?(route)
      snapshot(paid: @paid.key?(route)) do |store|
        store.check_delivery!(confirm!(store, route))
      end
      true
    rescue Refused
      false
    end

    private

    def verified? = @authority.is_a?(Authority::Verified)

    # A transfer carries sources and waits until no change of one is under
    # way. A search query carries none: it shares the barrier, so it still
    # waits for the exclusive steps (and for a source change only while one
    # of them waits in front of it), for Barrier::PATIENCE at most.
    def barrier_for(route) = route.is_a?(Route) && route.role == :reader ? :briefly_shared : :exclusive

    def destination(store, row)
      target = store.generation(row)
      id = row.approval.fetch('package_id')
      return unless target == store.target(id, retained: target)

      store.check_model!(id, target)
      label, region = store.recipient(id, target)
      { label:, region:, provider: target.provider, package_id: id }
    rescue Refused
      nil
    end

    def owner_of(ids)
      owners = Fragment.unscoped.where(organisation_id: @organisation_id, id: ids).distinct.limit(2).pluck(:fragmentable_type, :fragmentable_id)
      return unless owners.one?

      type, id = owners.sole
      type.constantize.unscoped.find_by(organisation_id: @organisation_id, id:) if SourceChanges::Tree::OWNERS.include?(type)
    end

    def record_usage(provider, model, action, tokens, count)
      org = Organisation.find(@organisation_id)
      ActsAsTenant.with_tenant(org) do
        metadata = action == Tariff::INDEXING ? { subject: @subject, fragment_count: count } : { call_type: 'semantic_search' }
        usage = Lalabase::Llm::UsageTracking.record_embedding(organisation: org, provider:, total_tokens: tokens, model:, action:, **metadata)
        raise Refused, :booking_failed unless usage&.persisted?
      end
    end

    def confirm!(store, route, before_send: false)
      raise Refused, :stale unless route.is_a?(Route) && !route.reason && ROLES.include?(route.role)

      resolution = Resolution.new(store:)
      answered = !before_send && route.role == :writer && @paid.key?(route)
      live = resolution.route(route.role, batch: route.batch_id, answered:)
      return live if route == live
      return live if !before_send && @paid.key?(route) && route.same_active_service?(live)

      raise Refused, live.reason if route.role == :build && verified? && %i[quota budget].include?(live.reason)

      if before_send && route.role == :writer
        # A build may have reserved a request while this writer waited for a token.
        raise Refused, :unsettled if live.reason == :unsettled && resolution.route(:writer, outlook: true) == route

        # Approval and cancellation can change the order history without moving
        # the writer. Retry from a fresh route only for the same place.
        changed = live.order_id != route.order_id || live.history_size != route.history_size
        raise Refused, :conflict if changed && !live.reason && Place.of(live) == Place.of(route)
      end

      raise Refused, :stale
    end

    # write: nil, :shared (an ordinary command) or :exclusive (a step that
    # relies on the sources standing still).
    def snapshot(write: nil, ceiling: false, **selection)
      raise Refused, :transaction_open if ApplicationRecord.connection.transaction_open?

      Rails.logger.silence do
        ApplicationRecord.uncached do
          ApplicationRecord.transaction(isolation: write ? :read_committed : :repeatable_read) do
            Register.lock! if ceiling && verified?
            case write
            when nil then ApplicationRecord.connection.execute('SET TRANSACTION READ ONLY')
            when :shared then Barrier.share(@organisation_id)
            when :briefly_shared then Barrier.share_briefly(@organisation_id)
            when :exclusive then Barrier.exclude(@organisation_id)
            end
            # Rows that point at the organisation may still be added: the
            # sources are the business of the lock above.
            org = Organisation.lock(write ? 'FOR NO KEY UPDATE' : false).find_by(id: @organisation_id) || raise(Refused, :invalid_organisation)
            ActsAsTenant.with_tenant(org) { yield Store.new(org:, authority: @authority, write: !write.nil?, **selection) }
          end
        end
      end
    rescue ActiveRecord::StatementInvalid, ActiveRecord::RecordNotSaved, ActiveRecord::RecordInvalid
      raise Refused.new(:conflict), cause: nil
    end
  end
end
