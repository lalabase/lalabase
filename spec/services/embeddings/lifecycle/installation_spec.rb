# frozen_string_literal: true

require_relative 'operations_support'
require_relative 'extraction_support'

RSpec.describe Embeddings::Lifecycle, 'installation', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'
  include ExtractionSupport

  before do
    allow(described_class::Release).to receive(:call).and_return(true)
    allow(described_class::Release).to receive(:installed?).and_return(true)
  end

  def during_activation(&change)
    hold_inside = Queue.new
    proceed = Queue.new
    transition(:start, approve_plan)
    perform_build
    ready = transition(:ready, live.resolve.order)
    allow(described_class::Register).to receive(:record).and_wrap_original do |original, **args|
      original.call(**args).tap do
        if current_run == :first && args[:action] == :complete && args[:result] == :ok
          hold_inside << true
          Timeout.timeout(10) { proceed.pop }
        end
      end
    end
    first, pid = in_thread(:first) { operations.call(action: :complete, **identity, order: ready, release:) }
    Timeout.timeout(10) { hold_inside.pop }
    second, pid2 = in_thread(:second, tenant: org, &change)
    waiting = waiting_for_lock?(pid2, within: 3)
    proceed << true
    reply = values_of(first, second)
    expect(reply.first.fetch(:order).state).to eq('completed')
    expect(reply.last).to be_truthy
    expect(waiting).to be(true)
  ensure
    stop([first, second], [pid, pid2], proceed)
  end

  %i[progress time run pages control].each do |label|
    it "holds the inventory lock through activation for #{label} updates" do
      permit
      repo = create(:project_repository, project:)
      indexed_symbol(repo:)
      index = ProjectIndex.find_by!(project_repository: repo)
      index.update!(layer_1_files_total: 1, layer_1_files_done: 1)
      run = create(:project_index_run, project_repository: repo, status: 'ready', incremental: false, commit_sha: 'a' * 40, files_count: 1, symbols_added: 1)
      if label == :pages
        set = create(:documentation_set, project:, project_repository: repo)
        sync = create(:documentation_sync_run, documentation_set: set)
      end
      during_activation do
        case label
        when :time then ProjectIndex.where(id: index.id).update_all(last_indexed_at: Time.current)
        when :progress then index.update_column(:layer_1_files_done, 0)
        when :run then ProjectIndexRun.where(id: run.id).update_all(incremental: true)
        when :pages then sync.update_column(:pages_synced, 1)
        when :control then ProjectIndex.where(id: index.id).update_all(last_indexed_commit: 'b' * 40)
        end
      end
    end
  end

  %i[content_type checksum words].each do |field|
    it "holds the inventory lock through activation for changes to a file's #{field}" do
      permit
      document = create(:document, organisation: org, project:)
      file = { io: synthetic_pdf(empty: true), filename: 'example.pdf', content_type: 'application/pdf', identify: false }
      version = create(:document_version, organisation: org, document:, document_version_file: file,
                                          plain_text_version: nil, plain_text_word_count: nil)
      document.update!(current_version: version)
      service = ExtractPlainTextProcessingService.new(version, document_accessor: :document_version_file, log_label: 'test')
      expect(service.process).to be(false)
      expect_empty_extraction(version)
      next_operation
      blob = version.document_version_file.blob
      ticket_text('in the approved index')
      during_activation do
        case field
        when :content_type then ActiveStorage::Blob.where(id: blob.id).update_all(content_type: 'text/plain')
        when :checksum then blob.update_column(:checksum, 'changed')
        when :words then version.update_column(:plain_text_word_count, 1)
        end
      end
    end
  end

  %i[record bulk expression upsert].each do |write|
    it "serialises changes of organisation through #{write} with activation on both sides" do
      permit
      other = create(:organisation)
      foreign = ActsAsTenant.with_tenant(other) { create(:project, organisation: other) }
      next_operation
      source, destination = write == :upsert ? [project, foreign] : [foreign, project]
      next_operation
      row = ActsAsTenant.with_tenant(source.organisation) { create(:project_capability, project: source) }
      next_operation
      target = { organisation_id: destination.organisation_id, project_id: destination.id }
      ticket_text('available') unless write == :upsert
      during_activation do
        ActsAsTenant.without_tenant do
          case write
          when :record then row.update_columns(target)
          when :bulk then ProjectCapability.where(id: row.id).update_all(target)
          when :expression then ProjectCapability.where(id: row.id).update_all(['organisation_id = ?, project_id = ?', *target.values])
          when :upsert then ProjectCapability.upsert_all([row.attributes.merge(target.stringify_keys)])
          end
        end
      end
      expect(ProjectCapability.unscoped.find(row.id)).to have_attributes(**target)
    end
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

  it 'retries only an unsent edit when the build already holds a reservation' do
    permit
    create(:project_capability, project:, description: 'original')
    order = start_build
    observe_during_transfer do
      clear_enqueued_jobs
      create(:project_capability, project:, description: 'subsequent')
      ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
      expect(queued(described_class::OperationsJob).pluck('executions')).to eq([1])
      expect(messages_for_job.sole).to include('work' => 'content', 'generation_id' => order.target_generation_id)
      expect(wire.calls.size).to eq(1)
    end
    wire.on_request = nil
    ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
    expect(messages_for_job).to be_empty
    expect(wire.calls.pluck(3)).to eq(%w[first first])
    expect(stored(order.target_generation_id, type: 'ProjectCapability').size).to eq(2)
    expect(hand_over(live.resolve.order).state).to eq('completed')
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

  it 'blocks an existing search client when the installation closes during the first build' do
    existing_index
    permit
    start_build
    client = Lalabase::Llm::Factory.for_feature(:semantic_search, org, space: :active)
    allow(described_class::Release).to receive(:call).and_return(false)
    expect { Lalabase::QueryEmbedding.embed('closed', org, provider: client) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'rechecks the original account after the last quota check on a legacy search' do
    existing_index
    permit
    start_build
    client = Lalabase::Llm::Factory.for_feature(:semantic_search, org, space: :active)
    args = identity.merge(credential_id: credential.id, **revocation)
    revoked = false
    allow(Lalabase::Llm::Gate).to receive(:ensure_within_quota!).and_wrap_original do |quota, *args_in, **options|
      quota.call(*args_in, **options).tap do
        next if revoked

        thread, pid = in_thread { operations.call(action: :revoke, **args) }
        expect(pid).not_to eq(backend_pid)
        revoked = thread.value.fetch(:revoked)
      end
    end
    expect { Lalabase::QueryEmbedding.embed('withdrawn', org, provider: client) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(revoked).to be(true)
    expect(wire.calls).to be_empty
  end

  %i[approved building].each do |phase|
    it "keeps the existing package and its search while the first order is #{phase}" do
      existing_index
      permit
      approved = approve_plan
      transition(:start, approved) if phase == :building
      review = Embeddings::Installation.review(org)
      check = review.check(organisation: org, user: admin, package: nil)
      expect(check.verdict).not_to eq(:choosable)
      expect(review.decide(organisation: org, user: admin, package: nil, token: nil)).not_to be_nil
      expect(org.reload.ai_package_id).to eq(package.id)
      query
      expect(wire.calls.pluck(3)).to eq(['first'])
    end
  end

  it 'blocks a direct change away from the package used by the first order' do
    existing_index
    permit
    approved = approve_plan
    review = Embeddings::Installation.review(org)
    check = review.check(organisation: org, user: admin, package: nil)
    params = check.choice&.params || Actors::SelectAiPackage.selection_params(org, package: nil)
    result = Actors::SelectAiPackage.call(organisation: org, current_user: admin, params:)
    expect(result.success?).to be(false)
    expect(org.reload.ai_package_id).to eq(package.id)
    expect(transition(:start, approved).state).to eq('building')
  end

  it 'does not reopen an unconfirmed legacy access after aborting the first build' do
    existing_index
    permit
    started = start_build
    credential.update_column(:access_token, wire.key('rotated'))
    transition(:abort, started, reason: 'access')
    expect { query }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect { Lalabase::Llm::Factory.for_feature(:semantic_search, org, space: :configured) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'accepts a rotation after an abort only for the confirmed account and shows both routes' do
    existing_index
    permit
    started = start_build
    account = revocation.fetch(:account_id)
    credential.update_column(:access_token, wire.key('rotated'))
    transition(:abort, started, reason: 'access')
    expect { query }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    fresh = run_action(:inspect_access, credential_id: credential.id)
    run_action(:confirm, **fresh, account_id: account, same_account: true)
    query
    expect(wire.calls.pluck(3, 4)).to eq([%w[first rotated]])
    view = Embeddings::Installation.review(org).overview(organisation: org)
    expect(view.gap).to be(true)
    expect(view.search.reason).to be_nil
    expect(view.indexing.stamp.model).to eq('first')
  end

  context 'with an existing Vertex search' do
    include_context 'native access', 'google'

    it 'checks for revocation before requesting an OAuth token' do
      existing_index
      permit
      start_build
      client = Lalabase::Llm::Factory.for_feature(:semantic_search, org, space: :active)
      run_action(:revoke, credential_id: credential.id, **revocation)
      expect { Lalabase::QueryEmbedding.embed('closed', org, provider: client) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      expect(wire.calls).to be_empty
    end
  end

  %i[revoked unconfirmed confirmed].each do |change|
    it "checks the original account for availability and catch-up after an abort with #{change} access" do
      existing_index
      permit
      started = start_build
      proof = revocation
      if change == :revoked
        run_action(:revoke, credential_id: credential.id, **proof)
      else
        credential.update_column(:access_token, wire.key('rotated'))
      end
      transition(:abort, started, reason: 'access')
      if change == :confirmed
        fresh = run_action(:inspect_access, credential_id: credential.id)
        run_action(:confirm, **fresh, account_id: proof.fetch(:account_id), same_account: true)
      end
      create(:note, organisation: org, project:, creator: admin, create_embeddings: true, content: 'waiting')
      clear_enqueued_jobs
      allowed = change == :confirmed
      %i[semantic_search content_indexing].each do |feature|
        next_operation
        expect(org.reload.ai_available_for?(feature).available?).to eq(allowed)
      end
      next_operation
      recipients = Lalabase::Llm::Factory.activation_recipients(org).slice(:search, :indexing)
      expect(recipients.keys).to match_array(allowed ? %i[search indexing] : [])
      next_operation
      expect(EmbeddingReprocessingService.pause_reason(org)).to eq(allowed ? nil : :access)
      next_operation
      expect(EmbeddingReprocessingService.new(org).call).to include(success: allowed, total_jobs: allowed ? 1 : 0)
      expect(queued(EmbeddingProcessingJob).size).to eq(allowed ? 1 : 0)
      expect(wire.calls).to be_empty
    end
  end

  it 'retains a revocation through abort and a new declaration for a different account' do
    existing_index
    permit
    started = start_build
    run_action(:revoke, credential_id: credential.id, **revocation)
    transition(:abort, started, reason: 'access')
    expect { query }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    attest
    expect { query }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
    expect(wire.calls).to be_empty
  end

  it 'keeps the original source after an abort when its access is still authorised' do
    existing_index
    permit
    transition(:abort, start_build, reason: 'operator')
    query
    expect(wire.calls.pluck(3)).to eq(['first'])
  end

  context 'after cancelling the first build' do
    before do
      credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
      existing_index
      permit
      transition(:abort, start_build, reason: 'operator')
      clear_enqueued_jobs
    end

    context 'with Vertex' do
      include_context 'native access', 'google'

      %i[disable detach].product([0, 1]).each do |action, at|
        it "stops before the next prediction on #{action} after #{at} signatures" do
          repo = create(:project_repository, project:)
          old = indexed_symbol(repo:)
          index = ProjectIndex.find_by!(project_repository: repo)
          attributes = old.attributes.symbolize_keys.slice(*Lalabase::Indexer::SymbolPersistence::EXTRACTED)
          incoming = Array.new(2) { |i| attributes.merge(signature: "def item_#{i}", name: "item_#{i}") }
          provider = Lalabase::Llm::Factory.for_embeddings(org, space: :configured)
          wire.on_request = lambda do |_call|
            next_operation
            expect(db.transaction_open?).to be(false)
            if transfers.size == at
              Organisation.find(org.id).update!(code_indexing_enabled: false) if action == :disable
              ProjectRepository.find(repo.id).destroy! if action == :detach
            end
            nil
          end
          expect do
            Lalabase::Indexer::SymbolPersistence.replace_standard(index:, symbols: incoming, provider:, base: index.last_indexed_commit) do
              { last_indexed_commit: 'b' * 40 }
            end
          end.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
          expect(transfers).to eq([native.request('vertex')] * at)
          expect(mints).to eq(1)
          expect(ContentEmbedding.count).to eq(0)
        end
      end

      %i[note project fragment].each do |kind|
        it "does not send a withdrawn #{kind} after OAuth" do
          if kind == :project
            item = create(:project_capability, project:, description: 'ordinary text')
          else
            item = create(:note, organisation: org, project:, creator: admin, content: 'first')
            item.fragments.create!(organisation: org, version_token: 'first', plain_text_content: 'first') if kind == :fragment
          end
          wire.on_request = lambda do |call|
            next_operation
            if call.last == 'mint'
              if kind == :project
                item.update_column(:description, 'changed')
              else
                item.update_column(:create_embeddings, false)
              end
            end
            nil
          end
          if kind == :note
            EmbeddingProcessingJob.new.perform(record_class: Note, record_id: item.id)
          else
            expect do
              Embeddings::OrganisationReindexer.call(organisation: org, metered: true)
            end.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
          end
          expect(transfers).to be_empty
          expect(mints).to eq(1)
          expect(ContentEmbedding.count).to eq(0)
          expect(org.ai_usages).to be_empty
        end
      end
    end

    [[:control, 2], [:revoke, 2], [:disable, 1], [:disable, 2], [:restart, 2]].each do |change, seq|
      it "protects generated project vectors on #{change} during request #{seq}" do
        approved = approve_plan if change == :restart
        repo = create(:project_repository, project:)
        create(:project_index, project_repository: repo, status: 'pending')
        vision = instance_double(Lalabase::Indexer::VisionGenerator, call: { content: 'vision', language: 'en' })
        cap = { name: 'Search', description: 'description', key_modules: [] }
        capabilities = instance_double(Lalabase::Indexer::CapabilityGenerator, call: { capabilities: [cap] })
        allow(Lalabase::Indexer::VisionGenerator).to receive(:new).and_return(vision)
        allow(Lalabase::Indexer::CapabilityGenerator).to receive(:new).and_return(capabilities)
        allow(Lalabase::Llm::Factory).to receive(:for_feature).and_call_original
        allow(Lalabase::Llm::Factory).to receive(:for_feature).with(:repository_indexing, anything, lane: :chat).and_return(nil)
        wire.on_request = lambda do |_call|
          next_operation
          if wire.calls.size == seq
            run_action(:revoke, credential_id: credential.id, **revocation) if change == :revoke
            transition(:start, approved) if change == :restart
            Organisation.find(org.id).update!(code_indexing_enabled: false) if change == :disable
          end
          nil
        end
        Dir.mktmpdir do |dir|
          cloner = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'b' * 40)
          allow(cloner).to receive(:call).and_yield(Pathname(dir))
          allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(cloner)
          if change == :control
            ProjectIndexerJob.new.perform(repo)
          else
            expect { ProjectIndexerJob.new.perform(repo) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
          end
        end
        expect(wire.calls.size).to eq(seq)
        expect(ContentEmbedding.count).to eq(change == :control ? 2 : seq - 1)
      end
    end

    it 'keeps one paid vector for the same note across deliveries' do
      note = create(:note, organisation: org, project:, creator: admin, content: 'first')
      2.times do
        next_operation
        EmbeddingProcessingJob.new.perform(record_class: Note, record_id: note.id)
      end
      expect(ContentEmbedding.where(embeddable: note.fragments.sole).count).to eq(1)
      expect(wire.calls.pluck(3)).to eq(['first'])
      expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[3, 1]])
    end

    it 'retains a paid standard catch-up and skips the next one' do
      item = create(:project_capability, project:, description: 'ordinary text')
      2.times do
        next_operation
        Embeddings::OrganisationReindexer.call(organisation: org, metered: true)
      end
      expect(ContentEmbedding.where(embeddable: item).count).to eq(1)
      expect(wire.calls.pluck(3)).to eq(['first'])
      expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[3, 1]])
    end

    [[:access, 2], [:indexing, 1], [:indexing, 2]].each do |reason, batch|
      it "keeps the previous symbols when #{reason} is revoked during batch #{batch}" do
        repo = create(:project_repository, project:)
        old = indexed_symbol(repo:)
        index = ProjectIndex.find_by!(project_repository: repo)
        attributes = old.attributes.symbolize_keys.slice(*Lalabase::Indexer::SymbolPersistence::EXTRACTED)
        incoming = Array.new(ProjectIndexerJob::LAYER_1_BATCH_SIZE + 1) { |i| attributes.merge(signature: "def item_#{i}", name: "item_#{i}") }
        provider = Lalabase::Llm::Factory.for_embeddings(org, space: :configured)
        wire.on_request = lambda do |_|
          expect(db.transaction_open?).to be(false)
          if wire.calls.size == batch
            if reason == :access
              run_action(:revoke, credential_id: credential.id, **revocation)
            else
              Organisation.find(org.id).update!(code_indexing_enabled: false)
            end
          end
          nil
        end
        expect do
          Lalabase::Indexer::SymbolPersistence.replace_standard(index:, symbols: incoming, provider:, base: index.last_indexed_commit) do
            { last_indexed_commit: 'b' * 40 }
          end
        end.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
        expect(wire.calls.size).to eq(batch)
        expect(index.reload.last_indexed_commit).to eq('a' * 40)
        expect(repo.code_symbols.pluck(:id)).to eq([old.id])
        expect(ContentEmbedding.count).to eq(0)
      end
    end

    it 'does not store a late note after the operator withdraws permission' do
      note = create(:note, organisation: org, project:, creator: admin, content: 'first')
      wire.on_request = lambda do |_|
        expect(db.transaction_open?).to be(false)
        run_action(:revoke, credential_id: credential.id, **revocation)
        nil
      end
      2.times do
        next_operation
        EmbeddingProcessingJob.new.perform(record_class: Note, record_id: note.id)
      end
      expect(ContentEmbedding.count).to eq(0)
      expect(wire.calls.pluck(3)).to eq(['first'])
      expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[3, 1]])
    end

    [ProjectIndexerJob, RepoReindexJob].each do |job|
      it "keeps ordinary signatures and their vectors through #{job}" do
        repo = create(:project_repository, project:)
        create(:project_layer4_vision, project:, content: 'local')
        index = create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
        clear_enqueued_jobs
        next_operation
        github = instance_double(Lalabase::Github::Client, changed_files: [{ filename: 'app/demo.rb', status: 'added' }])
        allow(Lalabase::Github::Client).to receive(:new).and_return(github)
        wire.on_request = lambda do |_|
          expect(db.transaction_open?).to be(false)
          nil
        end
        Dir.mktmpdir do |dir|
          path = Pathname(dir)
          path.join('app').mkpath
          path.join('app/demo.rb').write("def demo\nend\n")
          cloner = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'b' * 40)
          allow(cloner).to receive(:call).and_yield(path)
          allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(cloner)
          allow(job).to receive(:perform_later).and_call_original
          Embeddings::SourceChanges.pass_on(job, repo, **(job == RepoReindexJob ? { after_sha: 'b' * 40 } : {}))
          ActiveJob::Base.execute(take(job).sole)
        end
        expect(index.reload).to have_attributes(status: 'ready', last_indexed_commit: 'b' * 40)
        expect(repo.code_symbols.pluck(:name)).to eq(['demo'])
        expect(ContentEmbedding.where(embeddable: repo.code_symbols.sole).count).to eq(1)
        expect(wire.calls.pluck(3)).to eq(['first'])
        expect(org.ai_usages).to be_empty
      end
    end
  end

  it 'serialises the final dispatch check with revocation and releases the lock before HTTP' do
    permit
    create(:project_capability, project:, description: 'original')
    order = start_build
    args = identity.merge(credential_id: credential.id, **revocation)
    checking = Queue.new
    proceed = Queue.new
    withdrawn = Queue.new
    allow_any_instance_of(described_class::Authority::Verified).to receive(:dispatch!).and_wrap_original do |dispatch, *params|
      checking << true
      Timeout.timeout(10) { proceed.pop }
      dispatch.call(*params)
    end
    wire.on_request = lambda do |_call|
      expect(db.transaction_open?).to be(false)
      Timeout.timeout(10) { withdrawn.pop }
      nil
    end
    entry = take(described_class::OperationsJob).sole
    worker, pid = in_thread(:building) { ActiveJob::Base.execute(entry) }
    Timeout.timeout(10) { checking.pop }
    revoker, other_pid = in_thread(:withdrawing) do
      operations.call(action: :revoke, **args).tap { withdrawn << true }
    end
    waits = waiting_for_lock?(other_pid, within: 3)
    values_of(revoker) unless waits
    proceed << true
    values_of(worker, revoker)
    expect(waits).to be(true)
    expect(wire.calls.size).to eq(1)
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
  ensure
    withdrawn&.push(true)
    stop([worker, revoker], [pid, other_pid], proceed)
  end

  # Holds the barrier of the organisation while the block runs: shared, as a
  # change of a source does, or alone, as a final comparison does.
  def holding_the_barrier(side = :share)
    held = Queue.new
    release = Queue.new
    change, change_pid = in_thread(:change, tenant: org) do
      ApplicationRecord.transaction do
        described_class::Barrier.public_send(side, org.id)
        held << true
        Timeout.timeout(10) { release.pop }
      end
    end
    Timeout.timeout(10) { held.pop }
    yield release
    release << true
    values_of(change)
  ensure
    stop([change], [change_pid], release)
  end

  # A search query carries no source. Its last check beside a long change of a
  # source must not wait for it (and run into the patience of the exclusive
  # side); a transfer, which carries sources, still waits until it committed.
  # One waiter at a time: PostgreSQL queues a shared request behind a waiting
  # exclusive one.
  it 'lets the last check of a search pass beside a source change and holds a transfer behind it' do
    first_activation
    lifecycle = live
    routes = lifecycle.resolve
    holding_the_barrier do
      search, search_pid = in_thread(:search, answering: described_class::Refused) do
        lifecycle.with_transport_access(routes.reader, final: true)
        lifecycle.legacy_dispatch?(reader: true, rollback: false) { true }
      end
      expect(ended?(search, within: 5)).to be(true)
      expect(search.value).to be(false)
    ensure
      stop([search], [search_pid], nil)
    end
    checks = { writer: -> { lifecycle.with_transport_access(routes.writer, final: true) },
               standard: -> { lifecycle.legacy_dispatch?(reader: false, rollback: false) { true } } }
    # The scaffolding of each race repeats its own statements.
    Prosopite.pause do
      checks.each do |name, check|
        holding_the_barrier do |release|
          transfer, transfer_pid = in_thread(name, answering: described_class::Refused, &check)
          expect(waiting_lock_kind(transfer_pid)).to eq('advisory'), "#{name} waits for the change"
          release << true
          expect(values_of(transfer).sole).to eq(name == :writer ? nil : false)
        ensure
          stop([transfer], [transfer_pid], nil)
        end
      end
    end
  end

  # It still waits for the exclusive steps, and no longer than they would:
  # a search holds the request of a person.
  it 'lets the last check of a search wait for an exclusive step, for the patience of the barrier at most' do
    first_activation
    lifecycle = live
    routes = lifecycle.resolve
    # Long enough to see the search wait on a slow runner, short enough to
    # see it give up well before the holder lets go.
    stub_const("#{described_class::Barrier}::PATIENCE", '3s')
    checks = { transport: -> { lifecycle.with_transport_access(routes.reader, final: true) },
               standard: -> { lifecycle.legacy_dispatch?(reader: true, rollback: false) { true } } }
    Prosopite.pause do
      checks.each do |name, check|
        holding_the_barrier(:exclude) do
          search, search_pid = in_thread(name, answering: described_class::Refused, &check)
          expect(waiting_lock_kind(search_pid)).to eq('advisory'), "#{name} waits for the exclusive step"
          expect(ended?(search, within: 8)).to be(true), "#{name} gives up"
          expect(search.value.reason).to eq(:conflict)
        ensure
          stop([search], [search_pid], nil)
        end
      end
    end
  end

  it 'refreshes local full text on the addressed job even while sending is closed' do
    first_activation
    ticket = create(:ticket, organisation: org, project:, creator: admin, content: 'read this locally')
    clear_enqueued_jobs
    ActionText::RichText.where(record: ticket).update_all(body: 'replaced locally')
    allow(described_class::Release).to receive(:call).and_return(false)
    ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
    expect(ticket.fragments.reload.pluck(:plain_text_content).join).to include('replaced locally')
    expect(wire.calls).to be_empty
  end

  it 'keeps the local mirrors of posts and notes current on direct changes to Action Text' do
    first_activation
    ticket = create(:ticket, organisation: org, project:, creator: admin)
    post = create(:post, organisation: org, ticket:, user: admin, content: 'first version')
    notes = Array.new(2) do
      next_operation
      create(:note, organisation: org, project:, creator: admin, create_embeddings: true, content: 'first version')
    end
    next_operation
    clear_enqueued_jobs
    allow(described_class::Release).to receive(:call).and_return(false)
    ActionText::RichText.where(record: notes).update_all(body: 'new local phrase')
    next_operation
    post.rich_text_content.update!(body: 'new local phrase')
    jobs = take(described_class::OperationsJob)
    expect(jobs.size).to eq(3)
    jobs.each do |job|
      next_operation
      ActiveJob::Base.execute(job)
    end
    next_operation
    owners = Note.where(id: notes).preload(:fragments).to_a << post.reload
    owners.each do |owner|
      expect(owner.plain_text_version).to eq('new local phrase')
      expect(owner.plain_text_word_count).to eq(3)
      expect(owner.fragments.pluck(:plain_text_content).join).to include('new local phrase')
    end
    expect(wire.calls).to be_empty
  end

  it 'withdraws stale mirror text on a direct replacement or removal, including unverified attachments' do
    first_activation
    note = create(:note, organisation: org, project:, creator: admin, create_embeddings: true, content: 'first version')
    body = note.rich_text_content
    next_operation
    body.update_columns(body: '<p>new <action-text-attachment sgid="unknown"></action-text-attachment> phrase</p>')
    expect(note.reload.plain_text_version.split).to eq(%w[new phrase])
    expect(note.plain_text_word_count).to eq(2)
    next_operation
    body.delete
    expect(note.reload.plain_text_version).to be_blank
    expect(note.plain_text_word_count).to be_zero
    expect(wire.calls).to be_empty
  end

  it 'keeps the addressed repository update when sending is closed' do
    first_activation
    repo = create(:project_repository, organisation: org, project:)
    clear_enqueued_jobs
    Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, after_sha: 'a' * 40, trigger: 'push')
    allow(described_class::Release).to receive(:call).and_return(false)
    expect_any_instance_of(RepoReindexJob).to receive(:perform).with(repo, after_sha: 'a' * 40, trigger: 'push', triggered_by_user_id: nil) do
      expect(Embeddings::SourceChanges.addressed?).to be(true)
    end
    ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
    expect(wire.calls).to be_empty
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

  %w[pending indexing stale ready failed].each do |status|
    it "settles only a stranded initial repository job in #{status} after the first start" do
      permit
      approved = approve_plan
      clear_enqueued_jobs
      allow(ProjectIndexerJob).to receive(:perform_later).and_call_original
      repo = create(:project_repository, project:)
      old_job = take(ProjectIndexerJob).sole
      index = ProjectIndex.find_by!(project_repository: repo)
      expect(index.status).to eq('pending')
      expect(org.code_indexing?).to be(true)
      transition(:start, approved)
      expect(Embeddings::Installation.managed?(org.id)).to be(true)
      index.update!(status:) unless status == 'pending'
      expect(Lalabase::Indexer::GitCloner).not_to receive(:new)
      clear_enqueued_jobs
      next_operation
      ActiveJob::Base.execute(old_job)
      expect(messages_for_job).to be_empty
      expect(wire.calls).to be_empty
      expect(index.reload.status).to eq(status == 'pending' ? 'failed' : status)
      next unless status == 'pending'

      expect(index.error_message).to be_present
      expect(Neo::Repository::ConnectComponent::SETTLED_INDEX_STATUSES).to include(index.status)
      expect(Organisations::ProjectRepositoriesController::IN_PROGRESS_INDEX_STATUSES).not_to include(index.status)
      next_operation
      Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, trigger: 'manual', triggered_by_user_id: admin.id)
      expect(messages_for_job.sole.fetch('work')).to eq('reindex')
    end
  end

  %i[full difference fallback unchanged].each do |when_started|
    it "keeps an unaddressed #{when_started} run from becoming generation work during a first start" do
      permit
      approved = approve_plan
      repo = create(:project_repository, project:)
      create(:project_layer4_vision, project:, content: 'local')
      index = create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
      clear_enqueued_jobs
      next_operation
      github = instance_double(Lalabase::Github::Client)
      allow(Lalabase::Github::Client).to receive(:new).and_return(github)
      allow(github).to receive(:changed_files) do
        transition(:start, approved) if %i[fallback unchanged].include?(when_started)
        case when_started
        when :fallback then raise Lalabase::Github::Client::Error, 'unavailable'
        when :unchanged then []
        else [{ filename: 'app/demo.rb', status: 'added' }]
        end
      end
      Dir.mktmpdir do |dir|
        path = Pathname(dir)
        path.join('app').mkpath
        path.join('app/demo.rb').write("def demo\nend\n")
        cloner = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'b' * 40)
        allow(cloner).to receive(:call) do |&block|
          transition(:start, approved)
          block.call(path)
        end
        allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(cloner)
        if when_started == :full
          ProjectIndexerJob.new.perform(repo)
        else
          RepoReindexJob.new.perform(repo, after_sha: 'b' * 40)
        end
      end
      expect(Embeddings::Installation.managed?(org.id)).to be(true)
      changes = messages_for_job.reject { |payload| payload.fetch('role') == 'build' }
      changes.select { |payload| payload.fetch('role') == 'writer' }.each do |payload|
        next_operation
        described_class::OperationsJob.new.perform(payload)
      end
      expect(wire.calls).to be_empty
      expect(changes).to be_empty
      expect(index.reload.last_indexed_commit).to eq('a' * 40)
      expect(repo.code_symbols).to be_empty
    end
  end

  %i[standard addressed].product(%i[removed empty]).each do |mode, change|
    it "does not certify a concurrent delta (#{change}) as the inventory of an older #{mode} full scan" do
      first_activation if mode == :addressed
      permit if mode == :standard
      repo = create(:project_repository, project:)
      create(:project_layer4_vision, project:, content: 'local')
      index = create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready',
                                     layer_3_status: 'ready', layer_4_status: 'ready', last_indexed_commit: 'a' * 40)
      clear_enqueued_jobs
      next_operation
      changed = change == :empty ? [] : [{ filename: 'app/demo.rb', status: 'removed' }]
      github = instance_double(Lalabase::Github::Client, changed_files: changed)
      allow(Lalabase::Github::Client).to receive(:new).and_return(github)
      Dir.mktmpdir do |dir|
        path = Pathname(dir)
        path.join('app').mkpath
        path.join('app/demo.rb').write("def demo\nend\n")
        delta = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'b' * 40)
        allow(delta).to receive(:call).and_yield(path)
        full = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'f' * 40)
        allow(full).to receive(:call) do |&block|
          block.call(path)
          next_operation
          if mode == :addressed
            Embeddings::SourceChanges.pass_on(RepoReindexJob, repo, after_sha: 'b' * 40)
            ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
          else
            RepoReindexJob.new.perform(repo, after_sha: 'b' * 40)
          end
          expect(index.reload.last_indexed_commit).to eq('b' * 40)
          next_operation
        end
        allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(full, delta)
        if mode == :addressed
          Embeddings::SourceChanges.pass_on(ProjectIndexerJob, repo, trigger: 'manual')
          ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
        else
          ProjectIndexerJob.new.perform(repo, trigger: 'manual')
        end
      end
      next_operation
      expect_refusal(:unverified) { approve_plan } if mode == :standard
      expect(index.reload.last_indexed_commit).to eq('b' * 40)
      expect(repo.code_symbols).to be_empty
      expect(index).to have_attributes(layer_3_status: 'ready', layer_4_status: 'ready')
      expect(Neo::Repository::ConnectComponent::SETTLED_INDEX_STATUSES).to include(index.status)
      expect(Organisations::ProjectRepositoriesController::IN_PROGRESS_INDEX_STATUSES).not_to include(index.status)
      if change == :empty
        expect(repo.project_index_runs).to be_empty
        expect(index.status).to eq('failed')
      else
        expect(repo.project_index_runs.recent.first).to be_incremental
      end
    end
  end

  %i[ready pause resume revoke activate].each do |change|
    it "checks the original reader after #{change} of a different generation" do
      first_activation
      order = transition(:start, customer_order)
      next_operation
      reader = described_class::SearchIndex.new(organisation_id: org.id, authority: verified)
      vector = reader.embed('paid search', org)
      next_operation
      case change
      when :ready then transition(:ready, order)
      when :pause then transition(:pause, order, reason: 'operator')
      when :resume then transition(:resume, transition(:pause, order, reason: 'operator'))
      when :revoke then credential.update_column(:access_token, wire.key('other'))
      when :activate then hand_over(order)
      end
      next_operation
      search = -> { reader.nearest(embeddable_type: 'Fragment', organisation: org, query_vector: vector, limit: 1) }
      if %i[ready pause].include?(change)
        expect(search.call).to eq([])
      else
        expect(&search).to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
      end
      expect(wire.calls.size).to eq(1)
      expect(org.ai_usages.count).to eq(1)
    end
  end

  def run_indexer(mode, job, repo, **arguments)
    if mode == :addressed
      Embeddings::SourceChanges.pass_on(job, repo, **arguments)
      ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
    else
      job.new.perform(repo, **arguments)
    end
  end

  %i[standard addressed].product(%i[push manual]).each do |mode, trigger|
    [true, false].each do |superseded|
      it "reports the #{mode} #{trigger} failure only for the current index (superseded: #{superseded})" do
        first_activation if mode == :addressed
        permit if mode == :standard
        repo = create(:project_repository, project:)
        create(:project_layer4_vision, project:, content: 'local')
        index = create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
        clear_enqueued_jobs
        next_operation
        allow(Notifications::IndexOutcomeNotifier).to receive(:call)
        github = instance_double(Lalabase::Github::Client, changed_files: [{ filename: 'app/demo.rb', status: 'removed' }])
        allow(Lalabase::Github::Client).to receive(:new).and_return(github)
        # A manual lookup can also lose to a rescan of the same revision.
        revision = (trigger == :manual ? 'a' : 'b') * 40
        newer = lambda do
          next unless superseded

          Dir.mktmpdir do |dir|
            cloner = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: revision)
            allow(cloner).to receive(:call).and_yield(Pathname(dir))
            allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(cloner)
            next_operation
            run_indexer(mode, ProjectIndexerJob, repo, trigger: 'manual')
            expect(index.reload).to have_attributes(status: 'ready', last_indexed_commit: revision)
            next_operation
          end
        end
        if trigger == :manual
          allow(github).to receive(:latest_commit_sha) do
            newer.call
            raise Lalabase::Github::Client::NotFoundError
          end
          run_indexer(mode, RepoReindexJob, repo, trigger: 'manual')
        else
          older = instance_double(Lalabase::Indexer::GitCloner)
          allow(older).to receive(:call) do
            newer.call
            raise IOError, 'older push failed'
          end
          allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(older)
          expect { run_indexer(mode, RepoReindexJob, repo, after_sha: 'f' * 40) }.to raise_error(IOError, /older push failed/)
        end
        next_operation
        expect(repo.project_index_runs.recent.first).to have_attributes(status: 'failed', incremental: true)
        if superseded
          expect(index.reload).to have_attributes(status: 'ready', last_indexed_commit: revision)
          expect(Notifications::IndexOutcomeNotifier).not_to have_received(:call).with(repository: repo, outcome: :failed)
        else
          expect(index.reload.status).to eq('failed')
          expect(Notifications::IndexOutcomeNotifier).to have_received(:call).with(repository: repo, outcome: :failed).once
        end
        expect(wire.calls).to be_empty
      end
    end
  end

  %i[standard addressed].product(%i[before_read before_publish before_failure]).each do |mode, overlap|
    it "keeps the file count of the winning #{mode} scan after an overlapping checkout (#{overlap})" do
      first_activation if mode == :addressed
      permit if mode == :standard
      repo = create(:project_repository, project:)
      create(:project_layer4_vision, project:, content: 'local')
      index = create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
      clear_enqueued_jobs
      next_operation
      perform = -> { run_indexer(mode, ProjectIndexerJob, repo, trigger: 'manual') }
      # Even a rescan of the same revision can supersede an earlier checkout.
      revision = (overlap == :before_read ? 'b' : 'a') * 40
      Dir.mktmpdir do |dir|
        path = Pathname(dir)
        path.join('app').mkpath
        3.times { |i| path.join("app/demo#{i}.rb").write("# synthetic\n") }
        winner = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: revision)
        allow(winner).to receive(:call).and_yield(path)
        older = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'f' * 40)
        allow(older).to receive(:call) do |&block|
          block.call(path) if overlap == :before_publish
          next_operation
          perform.call
          expect(index.reload).to have_attributes(last_indexed_commit: revision, layer_1_files_total: 3, layer_1_files_done: 3)
          path.join('app/demo2.rb').delete
          next_operation
          block.call(path) if overlap == :before_read
          raise IOError, 'older checkout failed' if overlap == :before_failure
        end
        allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(older, winner)
        if overlap == :before_failure
          expect { perform.call }.to raise_error(IOError, /older checkout failed/)
        else
          perform.call
        end
      end
      next_operation
      expect(index.reload).to have_attributes(last_indexed_commit: revision, layer_1_files_total: 3, layer_1_files_done: 3, status: 'ready')
      expect(wire.calls).to be_empty
    end
  end

  it 'accepts an explicit full scan of one connected repository after a delta' do
    first_activation
    repo = create(:project_repository, project:)
    create(:project_layer4_vision, project:, content: 'local')
    index = create(:project_index, project_repository: repo, status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'a' * 40)
    create(:project_index_run, project_repository: repo, status: 'ready', incremental: true, files_count: 1, commit_sha: 'a' * 40)
    clear_enqueued_jobs
    next_operation
    expect(ProjectRepositoryPolicy.new(admin, repo).reindex?).to be(true)
    Embeddings::SourceChanges.pass_on(ProjectIndexerJob, repo, trigger: 'manual')
    expect(messages_for_job.sole).to include('work' => 'index', 'role' => 'local')
    Dir.mktmpdir do |dir|
      cloner = instance_double(Lalabase::Indexer::GitCloner, cloned_commit: 'a' * 40)
      allow(cloner).to receive(:call).and_yield(Pathname(dir))
      allow(Lalabase::Indexer::GitCloner).to receive(:new).and_return(cloner)
      next_operation
      ActiveJob::Base.execute(take(described_class::OperationsJob).sole)
    end
    expect(index.reload).to have_attributes(status: 'ready', last_indexed_commit: 'a' * 40)
    expect(repo.project_index_runs.recent.first).to have_attributes(trigger: 'manual', status: 'ready', incremental: false, commit_sha: 'a' * 40)
    expect(wire.calls).to be_empty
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

      it 'keeps the original reader model and sends only the build to the selected model' do
        existing_index
        create(:project_capability, project:, description: 'old')
        permit
        start_build
        query
        perform_build
        models = wire.calls.reject { |call| call.last == 'mint' }.pluck(3)
        expect(models).to eq([org.reload.active_embedding_space.embedding_model, package.embedding_model])
      end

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
