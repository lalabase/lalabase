# frozen_string_literal: true

# A quote for a single pass. Each physical request starts a new billing
# block. An estimate never serves as a bound on provider usage.
# Entry point: quote, units, measure
module Embeddings
  class Lifecycle
    class Tariff
      REGISTRY = Lalabase::Llm::ActionRegistry
      INDEXING = REGISTRY::DOCUMENT_INDEXING
      attr_reader :unit, :basis, :credit_terms

      def initialize(credential:, operator:, tokens_per_input:)
        @credential = credential
        @unit = operator ? 'micro_eur' : 'credits'
        @bound = tokens_per_input
        @rate = credential&.embedding_cost_per_1m_cents
        return unless @rate.is_a?(Integer) && (@rate.positive? || (@rate.zero? && !credential.included_in_quota?))

        @credit_terms = REGISTRY::ACTIONS.fetch(INDEXING)
        terms = ['request-v1', unit, @rate, credential.included_in_quota?, credit_terms, @bound]
        @basis = Digest::SHA256.hexdigest(terms.to_json)[0, 32].unpack('A8A4A4A4A12').join('-')
      end

      def self.credits(tokens) = REGISTRY.token_credits(tokens, **REGISTRY::ACTIONS.fetch(INDEXING))

      def units(tokens)
        raise Refused, :unpriced unless basis

        return self.class.credits(tokens) if unit == 'credits'

        (tokens * @rate).ceildiv(100)
      end

      def reservation(count)
        raise Refused, :unpriced unless basis
        raise Refused, :unbounded unless @bound

        units(count * @bound)
      end

      def quote(measurement, limit:)
        raise Refused, :unpriced unless basis
        raise Refused, :unbounded unless @bound && !measurement[:reasons].include?(:input_exceeds_bound)
        raise Refused, :unverified if measurement[:incomplete]

        limit ||= measurement.fetch(:upper) if unit == 'credits'
        raise Refused, :budget unless limit.is_a?(Integer) && limit >= measurement.fetch(:estimate)

        Authority::Price.new(unit, measurement.fetch(:estimate), limit, basis)
      end

      # A full pass, without credit for any previous vector. For an upper
      # bound use a separate request per input, even when batches are possible.
      def measure(organisation:, target:, restore: nil)
        sources = Preflight::Sources.new(organisation:, target:, cuts: StreamingCuts.new, require_full_scan: true)
        @requests = Requests.new(target) { |tokens| units(tokens) } if basis
        @records = @tokens = 0
        @incomplete = @oversize = false
        @gaps = Hash.new(0)
        existing = Vector.where(organisation_id: organisation.id, generation_id: restore).readonly if restore
        sources.each_batch do |batch|
          yield batch if block_given?
          batch.group_by(&:type).each do |type, entries|
            held = existing&.where(embeddable_type: type, embeddable_id: entries.map(&:id))&.pluck(:embeddable_id, :source_hash).to_h
            entries.each { |input| count(input) unless input.status == :ready && held[input.id] == input.source_hash }
          end
        end
        estimate = @requests&.total
        @oversize ||= @requests&.oversize
        reasons = sources.findings.keys & Census::UNRESOLVED_FINDINGS
        @incomplete ||= sources.owners.values.any? { |counts| counts.keys.intersect?(Census::UNRESOLVED) }
        reasons << :incomplete_sources if @incomplete
        reasons << :input_exceeds_bound if @oversize
        { records: @records, gaps: @gaps, tokens: @tokens, estimate:, unit:, upper: (@records * reservation(1) if basis && @bound && reasons.empty?),
          incomplete: reasons.any?, reasons: }
      end

      # While streaming an installation, retain no previous owner's cuts.
      class StreamingCuts < Preflight::Cuts
        def of(text)
          cut(text)
        end

        def compare(_owner, _expected)
          yield
        end
      end

      private

      def count(input)
        @incomplete ||= Census::UNRESOLVED.include?(input.status)
        return unless input.status == :ready

        @oversize ||= @bound && input.bytes > @bound
        @gaps[input.type] += 1
        @records += 1
        @tokens += input.characters.ceildiv(SwitchEstimate::CHARS_PER_TOKEN)
        @requests&.add(input)
      end

      # The plan and the review both round at physical request boundaries,
      # even when an existing order prevents issuing a new offer.
      class Requests
        attr_reader :oversize

        def initialize(target, &price)
          @provider = target.provider
          @room = Shipment.room(target) if ADAPTERS.include?(@provider)
          @price = price
          @total = 0
          @group = []
        end

        def add(input)
          return unless @room && !@oversize

          flush if @type != input.type || @group.size == @room
          @type = input.type
          @group << [input.bytes, input.characters.ceildiv(SwitchEstimate::CHARS_PER_TOKEN)]
        end

        def total
          flush
          @total if @room && !@oversize
        end

        private

        # Build takes a fixed number of inputs. Shipment then splits each
        # group by bytes. A byte split does not enlarge the original group.
        def flush
          return if @group.empty?

          RequestBatch.split(@group, provider: @provider, &:first).each do |request|
            @total += @price.call(request.sum(&:last))
          end
        rescue RequestBatch::InputTooLarge
          @oversize = true
        ensure
          @group.clear
        end
      end
    end
  end
end
