# frozen_string_literal: true

# The only application boundary for the generation services. Until a first
# start the existing index still serves. A permission failure after that
# never chooses a different recipient.
# Entry point: installed?, managed?, review, overview, search, changes
module Embeddings
  module Installation
    module_function

    def installed? = Lifecycle::Release.installed?

    def managed_ids = Lifecycle::Store.managed_ids

    def tracked?(organisation_id)
      installed? && Lifecycle::Store.tracked?(organisation_id)
    end

    def managed?(organisation_id)
      installed? && Lifecycle::Store.managed?(organisation_id)
    end

    def retain_standard(space)
      return unless space&.ai_credential_id

      Lifecycle::Release.remember!
      Lifecycle::Attestation.new(organisation_id: space.organisation_id, credential_id: space.ai_credential_id).retain
    end

    def retained_access?(space)
      return true unless installed? && space.ai_credential_id

      Lifecycle::Attestation.new(organisation_id: space.organisation_id, credential_id: space.ai_credential_id).retained_access?
    rescue Lifecycle::Refused
      false
    end

    def legacy_reader?(organisation_id)
      !installed? || Lifecycle::Store.legacy_reader?(organisation_id)
    end

    def legacy_writer?(organisation_id, rollback:)
      !installed? || Lifecycle::Store.legacy_access?(organisation_id, reader: false, rollback:)
    end

    # Only an installation that has taken charge of the index has an
    # order to check. Leave the ordinary, unstarted path untouched.
    def bound_standard?(organisation_id)
      installed? && Lifecycle::Store.started?(organisation_id)
    end

    def withdrawn_standard?(organisation_id)
      bound_standard?(organisation_id) && !legacy_reader?(organisation_id)
    end

    def legacy_dispatch?(organisation_id, reader:, rollback:, &)
      return true unless bound_standard?(organisation_id)

      lifecycle(organisation_id).legacy_dispatch?(reader:, rollback:, &)
    rescue Lifecycle::Refused
      false
    end

    # An aborted first build still binds the standard writer. Recheck the
    # provider outside SQL, then hold the source and access locks through the
    # local write. A delivery check must never nest inside that transaction.
    def store_standard(organisation, provider, &write)
      return ContentEmbedding.transaction { yield -> { provider.verify_embedding_access! } } unless bound_standard?(organisation.id)

      provider.verify_indexing_access!(organisation)
      lifecycle(organisation.id).store_standard(provider, &write)
    rescue Lifecycle::Refused
      raise Lalabase::Llm::Factory::MissingCredentialError.new(reason: :access_changed), cause: nil
    end

    def review(organisation)
      return unless organisation && tracked?(organisation.id)

      Lifecycle::Review.new(organisation_id: organisation.id, authority: authority(organisation.id))
    end

    # The model summary the AI hub, the indexing page and the admin page show.
    def overview(organisation)
      review(organisation)&.overview(organisation:)
    end

    # Advisory only. A transaction already in progress cannot be used to
    # issue a route or authorise a transfer.
    def decision(organisation)
      id = organisation.id
      return unless managed?(id)

      lifecycle(id).resolve(outlook: true)
    rescue Lifecycle::Refused
      nil
    end

    def available?(organisation, space)
      return Lalabase::Llm::Factory.embedding_search_blocker(organisation).nil? if space == :active && legacy_reader?(organisation.id)

      role = space == :active ? :reader : :writer
      route = decision(organisation)&.outlook&.fetch(role)
      route.present? && route.reason.nil?
    end

    def status(organisation)
      id = organisation.id
      lifecycle(id).status if installed?
    end

    def recipients(organisation)
      return unless installed? && organisation

      id = organisation.id
      # An empty set prevents a configuration fallback from advertising
      # the withdrawn account of a cancelled first attempt.
      return withdrawn_standard?(id) ? {} : nil unless managed?(id)

      lifecycle(id).recipients
    rescue Lifecycle::Refused
      {}
    end

    def catch_up(organisation, user)
      Lifecycle::CatchUp.new(organisation:, user:, authority: authority(organisation.id))
    end

    def fragments(organisation)
      return Fragment.with_sidecar_embedding if legacy_reader?(organisation.id)

      choice = decision(organisation)
      return Fragment.none unless choice&.reader&.generation_id

      Lifecycle::Readable.call(sources: Fragment.all, org: organisation, generation_id: choice.reader.generation_id,
                               dims: choice.active.dims)
    end

    def search(organisation)
      return if legacy_reader?(organisation.id)

      Lifecycle::SearchIndex.new(organisation_id: organisation.id, authority: authority(organisation.id))
    end

    def issued(query)
      Lifecycle::SearchIndex.issuer(query) if installed?
    end

    def authority(organisation_id)
      Lifecycle::Authority::Verified.new(organisation_id:)
    end

    def lifecycle(organisation_id)
      Lifecycle.new(organisation_id:, authority: authority(organisation_id))
    end

    # A single transaction can change records of several organisations.
    # Withdrawal and the barrier apply even before the first activation.
    class Changes < SourceChanges::Participant
      def join(organisation_ids)
        Lifecycle::Barrier.share(*organisation_ids)
      end

      def withdraw(organisation_id, sources)
        participant(organisation_id).withdraw(organisation_id, sources)
      end

      def deliver(organisation_id, sources, again: {})
        participant(organisation_id).deliver(organisation_id, sources, again:) if Installation.managed?(organisation_id)
      end

      def accept(job, repository, arguments)
        id = repository.organisation_id
        Installation.managed?(id) && participant(id).accept(job, repository, arguments)
      end

      # An unaddressed job can only keep the local full text current.
      def write(*) = nil

      private

      def participant(id)
        Lifecycle::Participant.new(authority: Installation.authority(id), jobs: Lifecycle::OperationsJob)
      end
    end

    # A repository job from the standard queue has no generation address.
    # It must withdraw obsolete inputs but cannot acquire a destination in
    # a commit callback, or turn a fallback into an addressed full scan.
    def repository_run(organisation_id, &)
      return yield unless installed? && !SourceChanges.addressed?

      participant = Lifecycle::Participant.new(authority: authority(organisation_id))
      SourceChanges::Context.set(changes: SourceChanges::Session.new(participant:), &)
    end

    def changes
      SourceChanges::Session.new(participant: Changes.new) if installed?
    end
  end
end
