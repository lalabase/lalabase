# frozen_string_literal: true

require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'installation', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'

  before do
    allow(described_class::Release).to receive(:call).and_return(true)
    allow(described_class::Release).to receive(:installed?).and_return(true)
  end

  def existing_index
    space = Embeddings::EnsureSpace.call(organisation: org)
    org.update_column(:active_embedding_space_id, space.id)
  end

  def query
    Embeddings::StandardIndex.embed('sample', org)
  end

  it 'uses the activation on the application path, including a return to the same deployment' do
    existing_index
    first = first_activation
    approved = customer_order
    query
    transition(:start, approved)
    query
    hand_over(live.resolve.order)
    query
    rollback = approve_plan(kind: 'rollback', limit: 0, scope: 'activate', restore_activation_id: first.id, restore_generation_id: first.target_generation_id)
    hand_over(transition(:start, rollback))
    query
    expect(wire.calls.pluck(3)).to eq(%w[first first another first])
    expect(org.ai_usages.pluck(:action)).to eq(['semantic_search'] * 4)
  end

  it 'never falls back to a space after the declaration is revoked' do
    existing_index
    first_activation
    run_action(:revoke, credential_id: credential.id, **revocation)
    expect { query }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'sends a new input to the approved writer only after the start' do
    first = first_activation
    approved = customer_order
    create(:project_capability, project:, description: 'before')
    expect(messages_for_job.sole['generation_id']).to eq(first.target_generation_id)
    clear_enqueued_jobs
    started = transition(:start, approved)
    create(:project_capability, project:, description: 'after')
    expect(messages_for_job.pluck('work', 'generation_id')).to eq([['build', started.target_generation_id], ['content', started.target_generation_id]])
  end

  it 'withdraws a revoked source even while the installation is closed for new orders' do
    first = first_activation
    input = note_text('withdrawn', create_embeddings: true)
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    expect(filed(first.target_generation_id)).not_to be_empty
    allow(described_class::Release).to receive(:call).and_return(false)
    Note.where(id: input.fragmentable_id).update_all(create_embeddings: false)
    expect(filed(first.target_generation_id)).to be_empty
  end

  it 'keeps delayed standard work and monthly catch-up away from both indexes' do
    existing_index
    first_activation
    note = create(:note, organisation: org, project:, create_embeddings: true, plain_text_version: 'changed')
    clear_enqueued_jobs
    EmbeddingProcessingJob.perform_now(record_class: Note, record_id: note.id)
    AiQuotaResumeJob.perform_now(org)
    Embeddings::SwitchWatcherJob.perform_now
    expect(wire.calls).to be_empty
    expect(ContentEmbedding.count).to eq(0)
    expect(queued(EmbeddingProcessingJob)).to be_empty
    expect(messages_for_job).to be_empty
    expect(note.fragments.reload).not_to be_empty
  end

  it 'rejects a stale package card without a reviewed offer even through the actor' do
    existing_index
    other = publish('another')
    params = Actors::SelectAiPackage.selection_params(org, package: other)
    first_activation
    result = Actors::SelectAiPackage.call(organisation: org, current_user: admin, params:)
    expect(result.success?).to be(false)
    expect(org.reload.ai_package_id).to eq(package.id)
    expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
  end

  it 'preserves the method and fragment metadata of a regular query' do
    first_activation
    search_index(verified).embed('sample', org)
    expect(org.ai_usages.sole.metadata.slice('method', 'fragment_count')).to eq('method' => 'semantic_search')
  end

  it 'lets the organisation choose its active package again without authorising a rebuild' do
    existing_index
    first = first_activation
    review = described_class::Review.new(organisation_id: org.id, authority: verified)
    [nil, package].each do |choice|
      next_operation
      check = review.check(organisation: org.reload, user: admin, package: choice)
      expect(check.verdict).to eq(:choosable)
      expect(review.decide(organisation: org, user: admin, package: choice, token: nil)).to be_nil
      result = Actors::SelectAiPackage.call(organisation: org, current_user: admin, params: check.choice.params, review:)
      expect(result.success?).to be(true)
      expect(org.reload.ai_package_id).to eq(choice&.id)
      expect(live.resolve.activation_id).to eq(first.id)
    end
    expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
    expect(wire.calls).to be_empty
  end

  it 'keeps the active generation available with an unrelated choice and reports its actual stock' do
    existing_index
    first_activation
    input = ticket_text('available')
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    org.update_columns(ai_package_id: nil, ai_package_tier_key: nil)
    expect(org.reload.ai_available_for?(:semantic_search)).to be_available
    expect(AiSyncStatusService.call(organisation: org)[:overview][:fragments_with_embeddings]).to eq(1)
    expect(Embeddings::IndexHealth.call(organisation: org, with_space: true).space[:embedding_model]).to eq('first')
  end

  it 'computes pending work and the opt-in notice from the actual writer after switching away from a package' do
    first_activation
    note = note_text('word', create_embeddings: true).fragmentable
    note.update_column(:embeddings_creation_flag, false)
    org.update_columns(ai_package_id: nil, ai_package_tier_key: nil)
    expect(EmbeddingReprocessingService.pause_reason(org.reload)).to be_nil
    org.update_column(:ai_enabled, false)
    factory = Lalabase::Llm::Factory
    expect(factory.activation_ready?(org)).to be(true)
    recipients = factory.activation_recipients(org)
    expect(recipients.fetch(:search)).to include('vectors.example.com')
    expect(recipients.fetch(:indexing)).to eq(recipients.fetch(:search))
    expect(factory.activation_regions(org).slice(:search, :indexing)).to eq(search: 'eu', indexing: 'eu')
    expect(wire.calls).to be_empty
  end

  it 'uses a qualified compatible model without accepting a URL or a path traversal' do
    first_activation
    selected = publish('vendor/embedding-v2')
    create(:project_capability, project:, description: 'body')
    check = described_class::Review.new(organisation_id: org.id, authority: verified).check(organisation: org, user: admin, package: selected)
    expect(check.verdict).to eq(:approvable)
    transition(:start, customer_order(selected))
    perform_build
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings vendor/embedding-v2 original]])
    %w[org-/name vendor/../model https://example.com vendor/sk-secret vendor/..].each do |name|
      expect(Embeddings::Preflight::Destination.stamp(provider: credential.provider, model: name, dims: 1536)[:model]).to be_nil
    end
  end

  it 'attributes ordinary document usage to its owner' do
    first_activation
    input = ticket_text('ordinary')
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    expect(org.ai_usages.sole.subject).to eq(input.fragmentable)
  end

  it 'blocks an operator cutover of an organisation with its own access even if a system target is given' do
    permit
    org.update_columns(ai_package_id: nil, ai_package_tier_key: nil, embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    expect_refusal(:own_access) { approve_plan }
    expect(live.resolve.order).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'shows the initial approval while the standard index continues to read and write' do
    existing_index
    permit
    approved = approve_plan
    expect(Embeddings::Installation.managed?(org.id)).to be(false)
    expect(Embeddings::Installation.status(org).order).to eq(approved)
    view = Embeddings::Installation.review(org).overview(organisation: org)
    expect(view).to have_attributes(state: :approved, search: have_attributes(reason: nil), indexing: have_attributes(reason: nil))
    query
    expect(wire.calls.pluck(3)).to eq(['first'])
    expect(Embeddings::ActivationBackfill.call(org)).to include(total_jobs: 0, managed: true)
    expect(messages_for_job).to be_empty
    expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
    expect(live.resolve.order).to eq(approved)
  end

  it 'allows only the authorised legacy reader during a first build' do
    existing_index
    permit
    start_build
    query
    review = Embeddings::Installation.review(org)
    expect(review.overview(organisation: org).search.reason).to be_nil
    run_action(:revoke, credential_id: credential.id, **revocation)
    expect { query }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls.pluck(3)).to eq(['first'])
  end

  it 'reports the actual search after activation, including when a package no longer selects it' do
    first_activation
    org.update_columns(ai_package_id: nil, ai_package_tier_key: nil)
    expect(described_class::Overview.call.fetch(:organisations).sole).to include(semantic: true, search_blocker: nil)
    expect(wire.calls).to be_empty
  end

  it 'uses the query issuer for hits, coverage and follow-up vectors and refuses stale and foreign queries' do
    first_activation
    fragment = ticket_text('available')
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [fragment.id])
    vector = query
    index = Embeddings::StandardIndex
    options = { embeddable_type: 'Fragment', organisation: org, query_vector: vector }
    expect(nearest(vector, from: index).map(&:record)).to eq([fragment])
    expect(index.vectors(**options, ids: [fragment.id]).keys).to eq([fragment.id])
    expect(index.covers?(**options)).to be(true)
    other = create(:organisation)
    error = Lalabase::Llm::Factory::MissingCredentialError
    expect { index.nearest(**options.merge(organisation: other), limit: 1) }.to raise_error(error)
    expect { index.covers?(**options.merge(query_vector: vector.dup)) }.to raise_error(error)
    expect { index.covers?(**options.merge(query_vector: vector.class.new(values: vector.to_a))) }.to raise_error(error)
    run_action(:revoke, credential_id: credential.id, **revocation)
    expect { index.vectors(**options, ids: [fragment.id]) }.to raise_error(error)
    expect(wire.calls.size).to eq(2)
  end

  def revocation
    proof = described_class::Attestation.new(organisation_id: org.id, credential_id: credential.id).current
    { previous_id: proof.fetch('id'), account_id: proof.fetch('account_id') }
  end

  it 'does not let unaddressed repository jobs create new work after activation' do
    first_activation
    repo = create(:project_repository, organisation: org, project:)
    clear_enqueued_jobs
    expect(Lalabase::Indexer::GitCloner).not_to receive(:new)
    ProjectIndexerJob.perform_now(repo)
    RepoReindexJob.perform_now(repo)
    expect(messages_for_job).to be_empty
    Embeddings::SourceChanges.pass_on(ProjectIndexerJob, repo)
    expect(messages_for_job.sole.fetch('work')).to eq('index')
  end

  %w[openai google openai_compatible].each do |vendor|
    context "serving an upgraded #{vendor} installation" do
      include_context 'native access', vendor unless vendor == 'openai_compatible'

      it 'keeps old vectors, routes ordinary searches and rejects the previous issuer on a return' do
        credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
        existing_index
        input = ticket_text('available after upgrade')
        old = create(:content_embedding, organisation: org, embeddable: input, **org.reload.active_embedding_space.triple)
        saved = old.attributes
        Embeddings::ReindexOrganisationJob.perform_later(org)
        permit
        start_build
        perform_build
        first = hand_over(live.resolve.order)
        take(Embeddings::ReindexOrganisationJob).each { |entry| ActiveJob::Base.execute(entry) }
        index = Embeddings::StandardIndex
        vector = ask(from: index)
        expect(nearest(vector, from: index).map(&:record)).to eq([input])
        changed = customer_order(publish('vectors-second'))
        transition(:start, changed)
        perform_build
        hand_over(live.resolve.order)
        expect { nearest(vector, from: index) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
        expect(nearest(ask(from: index), from: index).map(&:record)).to eq([input])
        rollback = approve_plan(kind: 'rollback', scope: 'activate', limit: 0,
                                restore_activation_id: first.id, restore_generation_id: first.target_generation_id)
        hand_over(transition(:start, rollback))
        expect { nearest(vector, from: index) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
        expect(nearest(ask(from: index), from: index).map(&:record)).to eq([input])
        expect(old.reload.attributes).to eq(saved)
        models = wire.calls.reject { |call| call.last == 'mint' }.pluck(3)
        expect(models).to eq([package.embedding_model, package.embedding_model, 'vectors-second', 'vectors-second', package.embedding_model])
      end
    end
  end
end
