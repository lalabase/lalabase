# frozen_string_literal: true

# What it would mean to approve one choice, measured for that very target.
# Entry point: report, moves?, selection_params
module Embeddings
  class Lifecycle
    # Everything a person is shown in front of an approval comes from one look,
    # so the state, the numbers and the offer belong together. The estimate is
    # counted for the target in question and never for what is stored as chosen.
    # It says how much there is to do. What may be spent is the price of the
    # offer, which only the authority can name.
    class Appraisal
      Report = Data.define(:decision, :candidate, :chosen, :ordered, :refusal, :offer, :today, :estimate, :progress, :missing, :unresolved,
                           :source_kept, :source, :destination, :choice)
      Choice = Data.define(:params, :chat, :ends_indexing)
      # The target the way the estimate reads one.
      Priced = Data.define(:provider, :model, :dims, :profile, :kind, :credential)
      Progress = Data.define(:held, :expected, :incomplete)

      def initialize(store:)
        @store = store
        @org = store.org
      end

      def report(actor:, package_id:)
        read_choice(package_id)
        moves = moves_to?(@candidate)
        offer = offer(actor:, package_id:, tier_key: @store.selection_tier_key) if moves && @decision.order.nil?
        # Two packages can share a deployment but make different promises.
        # Only the package named in the order is approved for this target.
        ordered = @decision.order && @candidate == @decision.approved && package_id == @store.pending.approval.fetch('package_id')
        # One pass over the texts covers both progress and the estimate.
        restoring = ordered && @decision.order_scope != 'full'
        @requests = Tariff::Requests.new(@candidate) { |tokens| Tariff.credits(tokens) } if moves && @store.verified? && !offer
        measure(package_id, estimated: moves && !restoring) if @org.ai_enabled? && (moves || @decision.order) && !(@store.verified? && offer)
        active = @store.active_disclosure
        current = { package_id: @store.active.approval.fetch('package_id'), known: active.recipient != :unknown, recipient: active.recipient } if active
        destination = @store.disclosure(package_id, @candidate)
        chosen = @store.selected_package_id == package_id
        choice = ordinary_choice(package_id, destination) unless moves || chosen
        # A package change compares the chosen packages. A model change
        # compares the accesses behind the search, which can be different.
        source = active && !choice ? active : selected_terms
        Report.new(decision: @decision, candidate: @candidate, chosen:, ordered:, refusal: @refusal, offer:, today: current,
                   source:, destination:, choice:,
                   estimate: estimate_for(offer), progress: @progress, missing: @missing, unresolved: @unresolved,
                   source_kept: @store.pending&.approval&.fetch('keep_source'))
      end

      # Whether a choice names another target than the one that answers. One
      # that names none leaves the search where it is, and so does a first one.
      def moves?(package_id)
        moves_to?(candidate(package_id))
      end

      # Under the organisation lock, check the terms and the effect on new
      # content again. This needs no estimate or new generation.
      def selection_params(package_id)
        read_choice(package_id)
        return if @store.selected_package_id == package_id || moves_to?(@candidate)

        ordinary_choice(package_id, @store.disclosure(package_id, @candidate))&.params
      end

      private

      def read_choice(package_id)
        @decision = Resolution.new(store: @store).decision(outlook: true)
        @candidate = candidate(package_id)
      end

      def candidate(package_id)
        @store.target(package_id).tap { |target| @store.check_model!(package_id, target) }
      rescue Refused => e
        @refusal = e.reason
        nil
      end

      def moves_to?(target)
        target.present? && @store.active.present? && target != @store.generation(@store.active)
      end

      def selected_terms
        @selected_terms ||= @store.disclosure(@store.selected_package_id, nil)
      end

      def ordinary_choice(package_id, destination)
        # Before the first activation the package still owns the live
        # reader. Only changes of tier can leave its access in place.
        return if @store.verified? && !@store.active && (@store.pending || @decision.gap)

        package = @store.package(package_id)
        return if package && (!package.published? || package.selection_tier_unusable?)

        independent = @store.verified? && @store.active
        return if !independent && Lalabase::Llm::Factory.embedding_switch?(@org, package:)

        # The controller may have loaded a different chat tier before this
        # transaction. Bind the public hint to the choice it describes.
        chat = if package
                 tier = package.default_selection_tier
                 { tier: tier.label, recipient: Lalabase::Llm::Factory.tier_recipient_label(tier), model: tier.effective_chat_model }
               else
                 { recipient: Lalabase::Llm::Factory.own_chat_recipient_label(@org) }
               end
        # A cancelled build can leave a gap without changing the activation.
        # Bind the same warning the page shows to the choice.
        writer = @decision.outlook.fetch(:writer)
        ends_indexing = @decision.gap && @candidate.nil? && writer.reason.nil? && %w[building ready].exclude?(writer.state)
        review_context = [@decision.activation_id, @decision.gap, ends_indexing, selected_terms.to_h, destination.to_h, chat]
        params = Actors::SelectAiPackage.selection_params(@org, package:, review_context:)
        Choice.new(params:, chat:, ends_indexing:)
      end

      # An order that is under way takes no second one beside it, and the first
      # index of an organisation is not set up from here.
      def offer(**choice)
        if @store.verified? && @org.ai_enabled?
          @estimate = Preflight::Estimate.new(organisation: @org, target: priced(choice.fetch(:package_id)))
          @missing = 0
        end
        Commands.new(store: @store).preview(**choice, kind: 'selection', scope: 'full', keep_source: true) do |batch|
          compare_active(batch)
        end
      rescue Refused => e
        @refusal = e.reason
        nil
      end

      # An approved quote has already visited every input. Count the
      # matching active vectors in those very batches, without another
      # pass over the texts. A refused quote uses the full census below.
      def compare_active(batch)
        vectors = Vector.of(organisation_id: @org.id, generation_id: @store.active.target_generation_id)
        batch.group_by(&:type).each do |type, inputs|
          ready = inputs.select { |input| input.status == :ready }
          hashes = vectors.where(embeddable_type: type, embeddable_id: ready.map(&:id)).pluck(:embeddable_id, :source_hash).to_h
          ready.each do |input|
            @estimate.add(input)
            @missing += 1 unless hashes[input.id] == input.source_hash
          end
        end
      end

      # Preflight prices a single legacy run. A generation bills separate
      # physical requests. Use the same rule for a review with no new
      # offer, including its quota warning.
      def estimate_for(offer)
        report = @estimate&.report
        return report unless report && @store.verified?

        credits = offer ? offer.price.estimated_units : @requests.total
        return report.merge(pricing: report.fetch(:pricing).merge(basis: :unknown, credits: nil, quota_credits: nil)) unless credits

        counted = report.dig(:quota, :state) == :not_counted ? 0 : credits
        report.merge(pricing: report.fetch(:pricing).merge(credits:, quota_credits: counted))
      end

      def measure(package_id, estimated:)
        @estimate = Preflight::Estimate.new(organisation: @org, target: priced(package_id)) if estimated
        ids = [@store.active, @store.pending].compact.map(&:target_generation_id).uniq
        census = Census.new(org: @org, target: @candidate, cuts: Tariff::StreamingCuts.new, generation_ids: ids, require_full_scan: @store.verified?)
        counted = census.count do |_type, inputs|
          inputs.each do |input|
            @unresolved = true if Census::UNRESOLVED.include?(input.status)
            next unless input.status == :ready

            @estimate&.add(input)
            @requests&.add(input)
          end
        end
        @unresolved ||= census.unresolved?
        @missing = lacking(counted, @store.active)&.then { |held, expected| expected - held }
        @progress = lacking(counted, @store.pending)&.then { |held, expected| Progress.new(held:, expected:, incomplete: @unresolved) }
      end

      # What a generation holds of the texts as they stand, and how many there are.
      def lacking(counted, row)
        stock = counted.fetch(row.target_generation_id).values if row
        [stock.sum { |counts| counts[:matching] }, stock.sum { |counts| counts[:expected] }] if stock
      end

      def priced(package_id)
        credential = @store.package(package_id)&.embedding_credential
        Priced.new(**@candidate.to_h.slice(:provider, :model, :dims, :profile), kind: credential ? 'system' : 'own', credential:)
      end
    end
  end
end
