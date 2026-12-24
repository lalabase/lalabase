# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'
require_relative 'native_support'

RSpec.describe Embeddings::Lifecycle, 'operator commands', :ci_guard, :chat_wire, :real_transactions do
  include_context 'generation work'
  include LockWaits

  let(:release) { -> { true } }
  let(:operations) { described_class::Operations }
  let(:identity) { { organisation_id: org.id, operator_id: operator.id } }
  let(:target) { { package_id: package.id, tier_key: 'fast', kind: 'cutover', limit: 500 } }

  def run_action(action, **args)
    next_operation
    operations.call(action:, **identity.merge(args), release:)
  end

  def attest
    access = run_action(:inspect_access, credential_id: credential.id)
    run_action(:declare, **access, tokens_per_input: 1000)
  end

  def permit
    attest
    run_action(:ceiling, limit: 500)
  end

  def approve_plan(**changes)
    plan = run_action(:plan, **target.merge(changes))
    run_action(:approve, offer: plan.fetch(:offer)).fetch(:order)
  end

  def transition(action, order, **args)
    run_action(action, order:, **args).fetch(:order)
  end

  def verified
    described_class::Authority::Verified.new(organisation_id: org.id, release:)
  end

  def live
    described_class.new(organisation_id: org.id, authority: verified)
  end

  def perform_build
    next_operation
    job = described_class::OperationsJob.new
    allow(job).to receive(:release).and_return(release)
    job.perform(messages_for_job.last)
  end

  def messages_for_job
    queued(described_class::OperationsJob).map { |entry| ActiveJob::Arguments.deserialize(entry['arguments']).sole }
  end

  it 'requires an attestation of the current row even for a callback-free rotation' do
    proof = attest
    original = live.resolve.proposal
    expect(original.recipient.fetch('account_id')).to eq(proof.fetch(:account_id))
    credential.update_column(:access_token, wire.key('rotated'))
    expect(live.resolve.proposal.recipient.fetch('account_id')).to be_nil
    fresh = run_action(:inspect_access, credential_id: credential.id)
    confirmed = run_action(:confirm, **fresh, account_id: proof.fetch(:account_id), same_account: true)
    expect(live.resolve.proposal).to eq(original)
    run_action(:revoke, credential_id: credential.id, account_id: proof.fetch(:account_id), previous_id: confirmed[:id])
    expect(live.resolve.proposal.recipient.fetch('account_id')).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'requires an installation limit and a separate explicit release' do
    attest
    plan = run_action(:plan, **target)
    expect_refusal(:no_ceiling) { run_action(:approve, offer: plan.fetch(:offer)) }
    run_action(:ceiling, limit: 500)
    expect_refusal(:closed) { operations.call(action: :approve, **identity, offer: plan.fetch(:offer)) }
    expect(counts).to eq([0, 0])
    expect(wire.calls).to be_empty
    expect(messages_for_job).to be_empty
  end

  %w[openai google openai_compatible].each do |vendor|
    context "using #{vendor}" do
      include_context 'native access', vendor unless vendor == 'openai_compatible'

      before do
        credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
        org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
        permit
      end

      it 'reserves before transport, charges the operator, and hands over only on command' do
        create(:project_capability, project:, description: 'ready for transport')
        order = approve_plan
        expect(messages_for_job).to be_empty
        expect(order.state).to eq('approved')
        started = transition(:start, order)
        expect(started.attempt).to eq(1)
        expect(wire.calls).to be_empty
        wire.on_request = lambda do |_call|
          next_operation
          expect(db.transaction_open?).to be(false)
          pending = live.resolve.order
          expect(pending.reserved_units).to be_positive
          expect(pending.inflight_batch).to be_present
          nil
        end
        perform_build
        expect(live.resolve.activation_id).to be_nil
        paid = live.resolve.order
        expect(paid.inflight_batch).to be_nil
        expect(paid.reserved_units).to be_positive
        ready_order = transition(:ready, paid)
        expect(live.resolve.activation_id).to be_nil
        completed = transition(:complete, ready_order)
        expect(live.resolve.activation_id).to eq(completed.id)
        expect(org.ai_usages.count).to eq(0)
        expect(org.ai_quota_ledger.used).to eq(0)
        if vendor == 'openai_compatible'
          expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first original]])
        else
          expect(transfers).to eq([native.request(marker)])
          expect(mints).to eq(native.minted ? 1 : 0)
        end
      end

      it 'does not try an unanswered request twice or clear a different delivery' do
        create(:project_capability, project:, description: 'ready for transport')
        transition(:start, approve_plan)
        wire.on_request = ->(call) { raise Net::ReadTimeout unless call.last == 'mint' }
        perform_build
        unresolved = live.resolve.order
        expect(unresolved.inflight_batch).to be_present
        expect { perform_build }.not_to change(wire.calls, :size)
        expect_refusal(:wrong_batch) { transition(:settle, unresolved, batch_id: SecureRandom.uuid, tokens: 0) }
        settled = transition(:settle, unresolved, batch_id: unresolved.inflight_batch.fetch('id'), tokens: 0)
        expect(settled.inflight_batch).to be_nil
        expect(settled.reserved_units).to eq(unresolved.reserved_units)
      end
    end
  end

  def hand_over(order)
    transition(:complete, transition(:ready, order))
  end

  def first_activation
    credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
    permit
    started = transition(:start, approve_plan)
    clear_enqueued_jobs
    hand_over(started)
  end

  def customer_order(other = publish('another'))
    review = described_class::Review.new(organisation_id: org.id, authority: verified)
    check = review.check(organisation: org, user: admin, package: other)
    expect(check.price.unit).to eq('credits')
    expect(check.token).to be_present
    next_operation
    review.decide(organisation: org, user: admin, package: other, token: check.token)
    live.resolve.order
  end

  it 'charges the confirmed switch once and keeps serving the approved source until handover' do
    original = first_activation
    create(:project_capability, project:, description: 'new capability')
    order = customer_order
    expect(order.state).to eq('approved')
    expect(live.resolve.writer.generation_id).to eq(original.target_generation_id)
    transition(:start, order)
    expect(live.resolve.reader.generation_id).to eq(original.target_generation_id)
    perform_build
    expect { perform_build }.not_to change(wire.calls, :size)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings another original]])
    expect(org.ai_usages.pluck(:action, :tokens_used, :credits_used)).to eq([['document_indexing', 3, 1]])
    expect(org.ai_quota_ledger.used).to eq(1)
    hand_over(live.resolve.order)
    next_operation
    expect(search_index(verified).embed('question', org)).to be_present
    expect(org.ai_usages.where(action: 'semantic_search').count).to eq(1)
    second = ticket_text('ordinary change')
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [second.id])
    expect(org.ai_usages.where(action: 'document_indexing').count).to eq(2)
  end

  it 'charges a paid invalid answer and leaves a gap instead of retrying it' do
    first_activation
    create(:project_capability, project:, description: 'still needs an answer')
    transition(:start, customer_order)
    wire.on_request = ->(_) { { data: [], usage: { total_tokens: 4 } } }
    perform_build
    expect(live.resolve.order.state).to eq('paused')
    expect(live.resolve.order.inflight_batch).to be_nil
    expect(org.ai_usages.pluck(:tokens_used)).to eq([4])
    expect { perform_build }.not_to change(wire.calls, :size)
  end

  it 'pauses a customer build when quota is exhausted after start' do
    first_activation
    create(:project_capability, project:, description: 'waiting')
    transition(:start, customer_order)
    org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    perform_build
    expect(live.resolve.order.reason).to eq('quota')
    expect(wire.calls).to be_empty
    expect(org.ai_usages).to be_empty
  end

  it 'stops before transport when the next physical request exceeds the remainder' do
    credential.update_columns(embedding_cost_per_1m_cents: 2)
    permit
    create(:project_capability, project:, description: 'short')
    transition(:start, approve_plan(limit: 1))
    perform_build
    expect(live.resolve.order.reason).to eq('budget')
    expect(live.resolve.order.reserved_units).to eq(0)
    expect(wire.calls).to be_empty
  end

  it 'refuses a stale receipt, an inactive operator and a changed deployment' do
    permit
    approved = approve_plan
    started = transition(:start, approved)
    expect_refusal(:stale) { transition(:start, approved) }
    paused = transition(:pause, started, reason: 'operator')
    credential.update_column(:region, 'us')
    expect_refusal { transition(:resume, paused) }
    operator.update_column(:active, false)
    expect_refusal(:unauthorized) { transition(:abort, paused, reason: 'operator') }
    expect(live.resolve.order).to eq(paused)
    expect(wire.calls).to be_empty
    journal = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value)
    expect(journal.map { |value| JSON.parse(value)['result'] }).to include('unauthorized', 'stale')
    expect(journal.join).not_to include(credential.access_token)
  end

  it 'serializes approvals across tenants and keeps a cancelled reservation in the total' do
    credential.update_columns(embedding_cost_per_1m_cents: 2)
    permit
    other = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
    other_id = identity.merge(organisation_id: other.id)
    access = operations.call(action: :inspect_access, **other_id, credential_id: credential.id)
    operations.call(action: :declare, **other_id, **access, tokens_per_input: 1000)
    create(:project_capability, project:, description: 'spent once')
    first = run_action(:plan, **target)
    second = operations.call(action: :plan, **other_id, **target)
    held = Queue.new
    proceed = Queue.new
    hold(described_class::Register, :lock!, :first, held, proceed)
    leader, pid = in_thread(:first) { operations.call(action: :approve, **identity, offer: first[:offer], release:) }
    Timeout.timeout(10) { held.pop }
    contender, pid2 = in_thread(:second, answering: described_class::Refused) do
      operations.call(action: :approve, **other_id, offer: second[:offer], release:)
    end
    expect(waiting_lock_kind(pid2)).to eq('advisory')
    proceed << true
    success, refused = values_of(leader, contender)
    expect(refused.reason).to eq(:ceiling)
    transition(:start, success.fetch(:order))
    perform_build
    aborted = transition(:abort, live.resolve.order, reason: 'operator')
    expect(aborted.reserved_units).to be_positive
    expect(described_class::Budget.committed).to eq(aborted.reserved_units)
    expect_refusal(:ceiling) { operations.call(action: :approve, **other_id, offer: second[:offer], release:) }
  ensure
    stop([leader, contender], [pid, pid2], proceed)
  end

  it 'takes an independent read-only snapshot for every tenant and keeps unknown prices separate' do
    credential.update_column(:embedding_cost_per_1m_cents, nil)
    create(:project_capability, project:, description: 'never print this text')
    create(:organisation, ai_enabled: false)
    clear_enqueued_jobs
    observed = []
    audit = ->(*args) { observed << args.last[:sql] }
    next_operation
    report = ActiveSupport::Notifications.subscribed(audit, 'sql.active_record') { described_class::Overview.call { next_operation } }
    expect(observed.grep(/\A\s*(INSERT|UPDATE|DELETE|TRUNCATE|ALTER|CREATE)/i)).to be_empty
    expect(observed.grep(/SET TRANSACTION READ ONLY/).size).to eq(2)
    expect(report[:totals].dig(:operator, :unknown_prices)).to eq(1)
    expect(report[:totals].dig(:operator, :known_micro_eur)).to be_nil
    expect(report.to_json).not_to include('never print this text')
    next_operation
    expect(described_class::Overview.call { next_operation }).to eq(report)
    expect(wire.calls).to be_empty
    expect(enqueued_jobs).to be_empty
  end

  def observe_during_transfer(&block)
    arrived = Queue.new
    proceed = Queue.new
    wire.on_request = lambda do |call|
      next if call.last == 'mint'

      arrived << true
      Timeout.timeout(10) { proceed.pop }
      nil
    end
    payload = messages_for_job.last
    job = described_class::OperationsJob.new
    allow(job).to receive(:release).and_return(release)
    worker, pid = in_thread(:worker) { job.perform(payload) }
    Timeout.timeout(10) { arrived.pop }
    expect(pid).not_to eq(backend_pid)
    yield
    proceed << true
    values_of(worker)
  ensure
    stop([worker], [pid], proceed)
  end

  %i[revoke disable region abort pause].each do |interruption|
    it "accounts for a late answer without filing it after #{interruption}" do
      first_activation
      create(:project_capability, project:, description: 'late result')
      order = transition(:start, customer_order)
      previous = live.resolve.activation_id
      observe_during_transfer do
        waiting = live.resolve.order
        expect(waiting.inflight_batch).to be_present
        case interruption
        when :revoke
          account_id = live.resolve.approved.recipient.fetch('account_id')
          previous_id = run_action(:inspect_access, credential_id: credential.id)[:previous_id]
          run_action(:revoke, credential_id: credential.id, account_id:, previous_id:)
        when :disable then org.update_column(:ai_enabled, false)
        when :region then credential.update_column(:region, 'us')
        else transition(interruption, waiting, reason: 'operator')
        end
      end
      expect(live.resolve.activation_id).to eq(previous)
      expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
      expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
      expect(wire.calls.size).to eq(1)
      expect(run_action(:status).fetch(:unsettled)).to be_empty
    end
  end

  it 'invalidates an offer on tariff change, even with no text' do
    permit
    offer = run_action(:plan, **target).fetch(:offer)
    account_id = live.resolve.proposal.recipient.fetch('account_id')
    credential.update_column(:embedding_cost_per_1m_cents, 4)
    current = run_action(:inspect_access, credential_id: credential.id)
    run_action(:confirm, **current, same_account: true, account_id:)
    expect_refusal(:stale) { run_action(:approve, offer:) }
    expect(counts).to eq([0, 0])
  end

  it 'requires a fresh role at confirmation and another check on start' do
    first_activation
    other = publish('changed')
    review = described_class::Review.new(organisation_id: org.id, authority: verified)
    check = review.check(organisation: org, user: admin, package: other)
    expect(check.token).to be_present
    membership.update_column(:active, false)
    expect(review.decide(organisation: org, user: admin, package: other, token: check.token).state).to eq(:refused)
    membership.update_column(:active, true)
    order = customer_order(other)
    membership.update_column(:active, false)
    expect_refusal(:unauthorized) { transition(:start, order) }
    expect(wire.calls).to be_empty
  end

  it 'cannot use another tenant, another access or its own unverified access' do
    permit
    different = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
    expect(verified.binding(organisation: different, package:, credential:)).to be_nil
    expect(verified.binding(organisation: org, package:, credential: create(:ai_credential))).to be_nil
    expect_refusal(:own_access) { run_action(:plan, **target.merge(package_id: nil, tier_key: nil)) }
    offer = run_action(:plan, **target).fetch(:offer)
    expect_refusal(:invalid_offer) { run_action(:approve, organisation_id: different.id, offer:) }
    expect_refusal(:invalid_offer) { run_action(:approve, operator_id: create(:beuser).id, offer:) }
    expect(wire.calls).to be_empty
  end

  it 'requires explicit resumption after queue delivery failed after the commit' do
    permit
    order = approve_plan
    jobs = described_class::OperationsJob
    allow(jobs).to receive(:build).and_raise(ActiveJob::EnqueueError)
    expect_refusal(:failed) { transition(:start, order) }
    expect(live.resolve.order.state).to eq('building')
    expect(messages_for_job).to be_empty
    allow(jobs).to receive(:build).and_call_original
    paused = transition(:pause, live.resolve.order, reason: 'interrupted')
    resumed = transition(:resume, paused)
    expect(resumed.attempt).to eq(2)
    expect(messages_for_job.sole['attempt']).to eq(2)
  end

  %w[en de].each do |language|
    it "keeps the maintenance boundary closed and reports errors in #{language}" do
      invoke = lambda do |action, args, expected|
        output = StringIO.new
        next_operation
        code = described_class::Console.call(action:, locale: language, input: StringIO.new(args.to_json), output:)
        expect(code).to eq(expected)
        expect(output.string).not_to include(credential.access_token)
        JSON.parse(output.string)
      end
      expect(invoke.call(:plan, {}, 64)['summary']).to eq(I18n.t!('embedding_operations.usage', locale: language))
      access = invoke.call(:inspect_access, identity.merge(credential_id: credential.id), 0)
      invoke.call(:declare, identity.merge(access.except('summary')).merge(tokens_per_input: 1000), 0)
      invoke.call(:ceiling, identity.merge(limit: 500), 0)
      plan = invoke.call(:plan, identity.merge(target), 0)
      approval = identity.merge(offer: plan.fetch('offer'))
      expect(invoke.call(:approve, approval, 1)['reason']).to eq('closed')
      invoke.call(:approve, approval.merge(release: true), 64)
      expect(counts).to eq([0, 0])
      expect(wire.calls).to be_empty
      expect(messages_for_job).to be_empty
    end
  end

  def start_build(**options)
    transition(:start, approve_plan(**options))
  end

  def return_to(activation, selection)
    expect { start_build(**returning(activation, to: selection), limit: 0) }.not_to(change { messages_for_job.size })
    perform_build # An old envelope must not start a build for a return.
    result = hand_over(live.resolve.order)
    expect(result.id).not_to eq(activation.id)
    expect(result.target_generation_id).to eq(activation.target_generation_id)
    result
  end

  def legacy_rows
    [EmbeddingSpace, ContentEmbedding].map { |model| model.order(:id).map(&:attributes) }
  end

  def interrupted_cutover
    # Two different source types take two requests on every adapter.
    start_build(limit: 40)
    attempts = 0
    wire.on_request = lambda do |call|
      next_operation
      next if call.last == 'mint'

      attempts += 1
      raise Net::ReadTimeout if attempts == 2
    end
    perform_build
    pending = live.resolve.order
    expect(pending.state).to eq('paused')
    expect(pending.inflight_batch).to be_present
    expect(pending.reserved_units).to eq(40)
    expect { perform_build }.not_to change(wire.calls, :size)
    settled = transition(:settle, pending, batch_id: pending.inflight_batch.fetch('id'), tokens: 3)
    expect_refusal(:budget) { transition(:resume, settled) }
    transition(:abort, settled, reason: 'budget')
    wire.on_request = ->(_) { next_operation && nil }
  end

  %w[openai google openai_compatible].each do |vendor|
    context "upgrading an existing #{vendor} index" do
      include_context 'native access', vendor unless vendor == 'openai_compatible'

      it 'keeps the previous rows through recovery, a customer change and two explicit returns' do
        credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
        fragment = ticket_text('existing item')
        capability = create(:project_capability, project:, description: 'original item')
        space = Embeddings::EnsureSpace.call(organisation: org)
        org.update!(active_embedding_space: space)
        create(:content_embedding, organisation: org, embeddable: fragment, **space.triple)
        Embeddings::ReindexOrganisationJob.perform_later(org)
        old = legacy_rows
        attest
        run_action(:ceiling, limit: 5000)
        interrupted_cutover
        start_build
        perform_build
        first = hand_over(live.resolve.order)
        expect(org.ai_usages).to be_empty
        reader = search_index(verified)
        expect(nearest(ask(from: reader), from: reader).map(&:record)).to include(fragment)
        participant = described_class::Participant.new(authority: verified)
        Embeddings::SourceChanges.with(participant) { capability.update!(description: 'changed item') }
        described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'ProjectCapability', ids: [capability.id])
        other = publish('vectors-second')
        selected = customer_order(other)
        expect(live.resolve.writer.generation_id).to eq(first.target_generation_id)
        transition(:start, selected)
        expect(live.resolve.reader.generation_id).to eq(first.target_generation_id)
        before = org.ai_quota_ledger.used
        perform_build
        second = hand_over(live.resolve.order)
        expect(org.ai_quota_ledger.used - before).to eq(2)
        requests = wire.calls.size
        returned = return_to(first, package)
        expect(returned.from_activation_id).to eq(second.id)
        again = return_to(second, other)
        expect(again.from_activation_id).to eq(returned.id)
        expect(live.resolve.activation_id).to eq(again.id)
        expect(wire.calls.size).to eq(requests)
        expect(legacy_rows).to eq(old)
        expect(queued(Embeddings::ReindexOrganisationJob).size).to eq(1)
      end
    end
  end

  it 'requires the last proof for revocation and an explicit same-account decision for a rotation' do
    proof = attest
    credential.update!(access_token: wire.key('rotated'))
    current = run_action(:inspect_access, credential_id: credential.id)
    expect_refusal(:same_account_required) { run_action(:confirm, **current, account_id: proof[:account_id]) }
    run_action(:confirm, **current, account_id: proof[:account_id], same_account: true)
    expect_refusal(:stale) do
      run_action(:revoke, credential_id: credential.id, account_id: proof[:account_id], previous_id: proof[:id])
    end
    run_action(:ceiling, limit: 500)
    create(:project_capability, project:, description: 'rotation example')
    start_build
    perform_build
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first rotated]])
  end

  it 'invalidates even a restored deployment after changes through different database write paths' do
    proof = attest
    changes = [
      -> { credential.update!(organization_id: 'changed') },
      -> { credential.update_columns(api_base: 'https://vectors.example.com/v2') },
      -> { AiCredential.where(id: credential.id).update_all(region: 'us') },
      -> { db.execute("UPDATE ai_credentials SET region='eu' WHERE id=#{db.quote(credential.id)}") },
      -> { credential.reload.encrypt }
    ]
    changes.each do |edit|
      edit.call
      expect(live.resolve.proposal.recipient['account_id']).to be_nil
      access = run_action(:inspect_access, credential_id: credential.id)
      run_action(:confirm, **access, account_id: proof[:account_id], same_account: true)
      expect(live.resolve.proposal.recipient['account_id']).to eq(proof[:account_id])
    end
    expect(wire.calls).to be_empty
  end

  context 'with a Vertex deployment' do
    include_context 'native access', 'google'

    %w[project_id location].each do |field|
      it "withholds even OAuth after a change of #{field}" do
        permit
        create(:project_capability, project:, description: 'location example')
        start_build
        expect(live.resolve(outlook: true).outlook.fetch(:build).reason).to be_nil
        next_operation
        value = field == 'project_id' ? 'changed' : 'us-central1'
        credential.update_column(:additional_config, credential.additional_config.merge(field => value))
        expect(live.resolve(outlook: true).outlook.fetch(:build).reason).to be_present
        perform_build
        expect(wire.calls).to be_empty
        expect(live.resolve.order.reserved_units).to eq(0)
      end
    end
  end

  it 'announces missing items in the plan and never quotes an unknown tariff' do
    permit
    create(:project_capability, project:, description: 'new input')
    volume = run_action(:plan, **target).fetch(:volume)
    expect(volume.fetch(:gaps)).to eq('ProjectCapability' => 1)
    credential.update_column(:embedding_cost_per_1m_cents, nil)
    attest
    expect_refusal(:unpriced) { run_action(:plan, **target) }
    expect(counts).to eq([0, 0])
  end

  it 'does not use a declaration on another credential with an identical model' do
    first_activation
    second = create(:ai_credential, :openai_compatible, :eu_company, :not_metered, region: 'eu', access_token: wire.key('second'),
                                                                                   embedding_cost_per_1m_cents: 2, api_base: credential.api_base)
    other = publish('first', access: second)
    run_action(:ceiling, limit: 1000)
    expect_refusal(:unknown) { approve_plan(kind: 'operator', package_id: other.id) }
    access = run_action(:inspect_access, credential_id: second.id)
    run_action(:declare, **access, tokens_per_input: 1000)
    create(:project_capability, project:, description: 'another access')
    start_build(kind: 'operator', package_id: other.id)
    decision = live.resolve
    expect(decision.approved.recipient['account_id']).not_to eq(decision.active.recipient['account_id'])
    perform_build
    hand_over(live.resolve.order)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first second]])
    expect(org.ai_usages).to be_empty
  end

  it 'commits just one of two reservations for the same attempt' do
    credential.update_column(:embedding_cost_per_1m_cents, 2)
    permit
    order = start_build(limit: 20)
    reserve = lambda do
      worker = described_class::Authority::Verified.new(organisation_id: org.id, release:, worker: described_class::Place.for(order))
      described_class.new(organisation_id: org.id, authority: worker).execute(:reserve, actor: operator, order:, units: 1, largest: 3)
    end
    held = Queue.new
    proceed = Queue.new
    hold(described_class::Register, :write, :first, held, proceed)
    first, first_pid = in_thread(:first, &reserve)
    Timeout.timeout(10) { held.pop }
    second, second_pid = in_thread(:second, answering: described_class::Refused, &reserve)
    expect(waiting_for_lock?(second_pid)).to be(true)
    proceed << true
    reserved, refused = values_of(first, second)
    expect(refused.reason).to eq(:stale)
    expect(live.resolve.order).to eq(reserved)
    expect(reserved.reserved_units).to eq(20)
    expect(wire.calls).to be_empty
  ensure
    stop([first, second], [first_pid, second_pid], proceed)
  end

  it 'rolls back a handover interrupted before commit and refuses to repeat it after commit' do
    original = first_activation
    run_action(:ceiling, limit: 1000)
    ready = transition(:ready, start_build(kind: 'operator', package_id: publish('changed').id))
    hold_inside = Queue.new
    proceed = Queue.new
    allow(described_class::Register).to receive(:record).and_wrap_original do |original_method, **args|
      original_method.call(**args).tap do
        if current_run == :first && args[:action] == :complete && args[:result] == :ok
          hold_inside << true
          Timeout.timeout(10) { proceed.pop }
          raise IOError
        end
      end
    end
    finish_order = -> { operations.call(action: :complete, **identity, order: ready, release:) }
    first, pid = in_thread(:first, answering: described_class::Refused, &finish_order)
    Timeout.timeout(10) { hold_inside.pop }
    expect(live.resolve.activation_id).to eq(original.id)
    proceed << true
    expect(values_of(first).sole.reason).to eq(:failed)
    expect(live.resolve.activation_id).to eq(original.id)
    winner, winner_pid = in_thread(:second, &finish_order)
    completed = values_of(winner).sole.fetch(:order)
    expect_refusal(:stale, &finish_order)
    expect(live.resolve.activation_id).to eq(completed.id)
    expect(wire.calls).to be_empty
  ensure
    stop([first, winner], [pid, winner_pid], proceed)
  end

  it 'keeps one reservation with no automatic resend after an interrupted response commit' do
    first_activation
    create(:project_capability, project:, description: 'aborted transaction')
    order = transition(:start, customer_order)
    allow(described_class::Register).to receive(:record).and_wrap_original do |original_method, **args|
      original_method.call(**args).tap { raise IOError if args[:action] == :settle && current_run == :worker }
    end
    expect { observe_during_transfer { expect(org.ai_usages).to be_empty } }.to raise_error(IOError)
    expect { perform_build }.not_to change(wire.calls, :size)
    interrupted = live.resolve.order
    expect(interrupted.state).to eq('paused')
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(org.ai_usages).to be_empty
    args = { batch_id: interrupted.inflight_batch.fetch('id'), tokens: 3 }
    transition(:settle, interrupted, **args)
    expect_refusal(:stale) { transition(:settle, interrupted, **args) }
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
  end

  it 'counts an operator response even when its access disappears during transfer' do
    credential.update_column(:embedding_cost_per_1m_cents, 2)
    permit
    create(:project_capability, project:, description: 'withdrawal')
    order = start_build
    observe_during_transfer do
      package.update_column(:embedding_credential_id, nil)
      credential.delete
    end
    expect(live.resolve.order.state).to eq('paused')
    expect(live.resolve.order.inflight_batch).to be_nil
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(org.ai_usages).to be_empty
    expect(wire.calls.size).to eq(1)
  end

  it 'starts just one attempt for two operators and never works it through a closed release' do
    permit
    approved = approve_plan
    second_identity = identity.merge(operator_id: create(:beuser).id)
    ready = Queue.new
    proceed = Queue.new
    hold(described_class::Register, :record, :first, ready, proceed)
    first, first_pid = in_thread(:first) { operations.call(action: :start, order: approved, **identity, release:) }
    Timeout.timeout(10) { ready.pop }
    expect(messages_for_job).to be_empty
    expect(live.resolve.order).to eq(approved)
    second, second_pid = in_thread(:second, answering: described_class::Refused) do
      operations.call(action: :start, order: approved, **second_identity, release:)
    end
    expect(waiting_for_lock?(second_pid)).to be(true)
    proceed << true
    started, refused = values_of(first, second)
    expect(refused.reason).to eq(:stale)
    payload = messages_for_job.sole
    expect(payload.fetch('attempt')).to eq(1)
    described_class::OperationsJob.new.perform(payload)
    expect(live.resolve.order).to eq(started.fetch(:order))
    expect(wire.calls).to be_empty
    expect_refusal(:closed) { operations.call(action: :ready, **identity, order: started.fetch(:order)) }
  ensure
    stop([first, second], [first_pid, second_pid], proceed)
  end

  it 'recovers from a lost caller after committed enqueue without creating a second message' do
    permit
    approved = approve_plan
    jobs = described_class::OperationsJob
    allow(jobs).to(receive(:build).and_wrap_original { |enqueue, order| enqueue.call(order).tap { raise IOError } })
    first, pid = in_thread(:first, answering: described_class::Refused) { operations.call(action: :start, **identity, order: approved, release:) }
    expect(values_of(first).sole.reason).to eq(:failed)
    expect_refusal(:stale) { transition(:start, approved) }
    expect(live.resolve.order.attempt).to eq(1)
    expect(messages_for_job.size).to eq(1)
    expect(wire.calls).to be_empty
  ensure
    stop([first], [pid], nil)
  end

  it 'refuses drift after readiness while keeping the last activation' do
    previous = first_activation
    run_action(:ceiling, limit: 1000)
    ready = transition(:ready, start_build(kind: 'operator', package_id: publish('next').id))
    other, pid = in_thread(:editor, tenant: org) { create(:project_capability, project:, description: 'new after ready') }
    values_of(other)
    expect_refusal(:incomplete) { transition(:complete, ready) }
    expect(live.resolve.activation_id).to eq(previous.id)
    expect(wire.calls).to be_empty
  ensure
    stop([other], [pid], nil)
  end

  it 'keeps unpriced own access out of operator sums and reports exhausted search quota' do
    credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
    org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    own = create(:organisation, ai_package: nil, embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    next_operation
    result = described_class::Overview.call { next_operation }
    expect(result[:organisations].find { |row| row[:organisation_id] == org.id }).to include(semantic: false, payer: :operator)
    expect(result[:organisations].find { |row| row[:organisation_id] == own.id }).to include(payer: :own, estimate: nil)
    expect(result[:totals][:own]).to include(unknown_prices: 1, known_micro_eur: nil)
    expect(wire.calls).to be_empty
  end

  it 'rejects a second claimed actor at the process boundary' do
    access = run_action(:inspect_access, credential_id: credential.id)
    data = identity.merge(access, tokens_per_input: 1000, actor_id: 'invented text')
    output = StringIO.new
    result = described_class::Console.call(action: :declare, input: StringIO.new(data.to_json), output:, locale: :en)
    expect(result).to eq(64)
    expect(SystemSetting.where("key LIKE 'embedding_operations:%'").pluck(:value).join).not_to include('invented text')
    expect(live.resolve.proposal.recipient['account_id']).to be_nil
  end

  it 'retains the operator liability if a tenant is removed' do
    other = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
    id = identity.merge(organisation_id: other.id)
    access = operations.call(action: :inspect_access, **id, credential_id: credential.id)
    operations.call(action: :declare, **id, **access, tokens_per_input: 1000)
    permit
    offer = operations.call(action: :plan, **id, **target).fetch(:offer)
    operations.call(action: :approve, **id, offer:, release:)
    expect(described_class::Budget.committed).to eq(500)
    other.delete
    expect(described_class::Budget.committed).to eq(500)
    expect_refusal(:ceiling) { approve_plan }
  end

  it 'serves the search that paid the last credit but refuses a new request' do
    credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
    permit
    fragment = ticket_text('readable')
    start_build
    perform_build
    hand_over(live.resolve.order)
    org.update_columns(ai_quota_credits_override: 1, ai_quota_buffer_override: 0)
    reader = search_index(verified)
    query = ask(from: reader)
    expect(nearest(query, from: reader).map(&:record)).to include(fragment)
    expect { ask(from: reader) }.to raise_error(Lalabase::Llm::QuotaExceededError)
    expect(org.ai_quota_ledger.used).to eq(1)
    expect(wire.calls.size).to eq(2)
  end

  it 'files the ordinary edit that paid the last credit' do
    first_activation
    org.update_columns(ai_quota_credits_override: 1, ai_quota_buffer_override: 0)
    row = ticket_text('last permitted input')
    write = lambda do
      next_operation
      described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [row.id])
    end
    expect(write.call).to eq([row.id])
    expect_refusal(:quota, &write)
    expect(org.ai_quota_ledger.used).to eq(1)
    expect(wire.calls.size).to eq(1)
  end

  it 'books a paid customer response even if the serving credential was deleted' do
    first_activation
    create(:project_capability, project:, description: 'paid reply')
    order = transition(:start, customer_order)
    observe_during_transfer do
      AiPackage.where(embedding_credential_id: credential.id).update_all(embedding_credential_id: nil)
      credential.delete
    end
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(live.resolve.order.inflight_batch).to be_nil
    expect(org.ai_usages.pluck(:ai_credential_id, :tokens_used, :credits_used, :cost_cents)).to eq([[nil, 3, 1, BigDecimal('0.000006')]])
    expect(org.ai_quota_ledger.used).to eq(1)
    expect(wire.calls.size).to eq(1)
  end

  it 'never restores an outstanding route by confirming a revoked proof' do
    first_activation
    create(:project_capability, project:, description: 'old request')
    order = transition(:start, customer_order)
    observe_during_transfer do
      account_id = live.resolve.approved.recipient.fetch('account_id')
      current = run_action(:inspect_access, credential_id: credential.id)
      run_action(:revoke, account_id:, credential_id: credential.id, previous_id: current.fetch(:previous_id))
      revoked = run_action(:inspect_access, credential_id: credential.id)
      expect_refusal(:revoked) { run_action(:confirm, **revoked, account_id:, same_account: true) }
      run_action(:declare, **revoked, tokens_per_input: 1000)
    end
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
  end

  it 'distinguishes a permitted next action from authority to execute it' do
    permit
    approved = approve_plan
    expect(live.resolve(outlook: true).action).to eq(:start)
    expect_refusal(:unauthorized) { live.execute(:start, actor: operator, order: approved) }
    started = transition(:start, approved)
    expect(live.resolve(outlook: true).action).to eq(:ready)
    transition(:ready, started)
    expect(live.resolve(outlook: true).action).to eq(:complete)
  end

  it 'rejects an input beyond the attested billing bound before any request' do
    credential.update_columns(embedding_cost_per_1m_cents: 2)
    access = run_action(:inspect_access, credential_id: credential.id)
    run_action(:declare, **access, tokens_per_input: 1)
    run_action(:ceiling, limit: 1)
    create(:project_capability, project:, description: 'input')
    expect_refusal(:unbounded) { approve_plan(limit: 1) }
    expect(wire.calls).to be_empty
  end

  it 'shows the same credits as the confirmed price for two physical requests' do
    first_activation
    other = publish('another')
    ticket_text('first input')
    create(:project_capability, project:, description: 'second input')
    review = described_class::Review.new(organisation_id: org.id, authority: verified)
    check = review.check(organisation: org, user: admin, package: other)
    expect(check.price.estimated_units).to eq(2)
    expect(check.estimate.credits).to eq(2)
    expect(wire.calls).to be_empty
  end

  it 'journals the plan and the actual final receipt even after a repeated command' do
    permit
    started = start_build
    ready = transition(:ready, started)
    transition(:complete, ready)
    expect_refusal(:stale) { transition(:complete, ready) }
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").order(:created_at).pluck(:value).map { |json| JSON.parse(json) }
    expect(events.pluck('action')).to include('inspect_access', 'plan')
    expect(events.last.dig('actual', 'state')).to eq('completed')
    expect(events.last.dig('expected', 'state')).to eq('ready')
    expect(events.to_json).not_to include(credential.access_token, 'price_basis')
  end

  it 'holds the customer quota decision across a late change of the counting flag' do
    first_activation
    credential.update_column(:included_in_quota, false)
    attest
    create(:project_capability, project:, description: 'not counted')
    order = transition(:start, customer_order)
    observe_during_transfer { credential.update_column(:included_in_quota, true) }
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
    expect(org.ai_quota_ledger.used).to eq(0)
    expect(wire.calls.size).to eq(1)
  end

  def console_task(name, data, expected, *args)
    next_operation
    task = Rake::Task["embeddings:operations:#{name}"]
    task.reenable
    previous = [$stdin, $stdout]
    $stdin = StringIO.new(data.to_json)
    $stdout = StringIO.new
    code = begin
      task.invoke(*args)
      0
    rescue SystemExit => e
      e.status
    end
    expect(code).to eq(expected)
    result = JSON.parse($stdout.string)
    summary = { 1 => :refused, 64 => :usage }.fetch(code, name)
    expect(result['summary']).to eq(I18n.t!("embedding_operations.#{summary}", locale: ENV.fetch('LOCALE')))
    expect($stdout.string).not_to include(credential.access_token, 'private source')
    result.except('summary').symbolize_keys
  ensure
    $stdin, $stdout = previous if previous
  end

  %w[en de].each do |language|
    it "runs every local task through JSON in #{language} and refuses to advance even valid orders" do
      previous = ENV['LOCALE']
      ENV['LOCALE'] = language
      Rails.application.load_tasks unless Rake::Task.task_defined?('embeddings:operations:estimate')
      console_task(:estimate, {}, 0)
      console_task(:ceiling, identity.merge(limit: 500), 64, 'extra')
      access = console_task(:inspect_access, identity.merge(credential_id: credential.id), 0)
      proof = console_task(:declare, identity.merge(access, tokens_per_input: 1000), 0)
      console_task(:ceiling, identity.merge(limit: 500), 0)
      plan = console_task(:plan, identity.merge(target), 0)
      expect(console_task(:approve, identity.merge(offer: plan.fetch(:offer)), 1)[:reason]).to eq('closed')
      closed = lambda do |action, order, **opts|
        result = console_task(action, identity.merge(order:, **opts), 1)
        expect(result[:reason]).to eq('closed')
      end
      order = approve_plan
      closed.call(:start, order)
      closed.call(:abort, order, reason: 'operator')
      building = transition(:start, order)
      closed.call(:pause, building, reason: 'operator')
      closed.call(:ready, building)
      ready = transition(:ready, building)
      closed.call(:complete, ready)
      create(:project_capability, project:, description: 'private source')
      transition(:resume, ready)
      wire.on_request = ->(_) { raise Net::ReadTimeout }
      perform_build
      pending = console_task(:status, identity, 0).fetch(:order)
      batch_id = pending.fetch('inflight_batch').fetch('id')
      closed.call(:settle, pending, batch_id:, tokens: 0)
      settled = transition(:settle, pending, batch_id:, tokens: 0)
      closed.call(:resume, settled)
      current = console_task(:inspect_access, identity.merge(credential_id: credential.id), 0)
      confirmed = console_task(:confirm, identity.merge(current, account_id: proof[:account_id], same_account: true), 0)
      console_task(:revoke, identity.merge(credential_id: credential.id, account_id: proof[:account_id], previous_id: confirmed[:id]), 0)
      expect(wire.calls.size).to eq(1)
      expect(messages_for_job.size).to eq(2)
    ensure
      previous ? ENV['LOCALE'] = previous : ENV.delete('LOCALE')
    end
  end

  it 'names budget when the first physical request consumed all remaining units' do
    credential.update_column(:embedding_cost_per_1m_cents, 2)
    permit
    wire.on_request = ->(_) { next_operation && nil }
    ticket_text('one')
    create(:project_capability, project:, description: 'two')
    start_build(limit: 20)
    perform_build
    expect(live.resolve.order).to have_attributes(state: 'paused', reason: 'budget', reserved_units: 20)
    expect(wire.calls.size).to eq(1)
    expect(org.ai_usages).to be_empty
  end

  it 'names quota when the last available credit was spent by the first request' do
    first_activation
    org.update_columns(ai_quota_credits_override: 1, ai_quota_buffer_override: 0)
    wire.on_request = ->(_) { next_operation && nil }
    ticket_text('one')
    create(:project_capability, project:, description: 'two')
    transition(:start, customer_order)
    perform_build
    expect(live.resolve.order).to have_attributes(state: 'paused', reason: 'quota', reserved_units: 1)
    expect(wire.calls.size).to eq(1)
    expect(org.ai_quota_ledger.used).to eq(1)
  end

  it 'charges actual usage against quota independently of the conservative order reservation' do
    first_activation
    access = run_action(:inspect_access, credential_id: credential.id)
    run_action(:confirm, **access, tokens_per_input: 8192, account_id: live.resolve.active.recipient.fetch('account_id'), same_account: true)
    org.update_columns(ai_quota_credits_override: 4, ai_quota_buffer_override: 0)
    create(:project_capability, project:, description: 'small input')
    transition(:start, customer_order)
    perform_build
    expect(wire.calls.size).to eq(1)
    expect(org.ai_quota_ledger.used).to eq(1)
    expect(live.resolve.order).to have_attributes(state: 'building', reserved_units: 9)
  end

  it 'does not add metering to ordinary project indexing' do
    first_activation
    row = create(:project_capability, project:, description: 'ordinary change')
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'ProjectCapability', ids: [row.id])
    expect(wire.calls.size).to eq(1)
    expect(org.ai_usages).to be_empty
  end

  it 'never prints credentials embedded in current or historical model names' do
    model = "bad-#{credential.access_token}"
    package.update_column(:embedding_model, model)
    create(:content_embedding, organisation: org, embeddable: ticket_text('sample'), embedding_model: model)
    next_operation
    result = described_class::Overview.call { next_operation }
    expect(result.to_json.include?(credential.access_token)).to be(false)
    expect(result[:organisations].sole[:reasons]).to include(:invalid_model)
    expect(wire.calls).to be_empty
  end

  context 'metering a multi-fragment document' do
    include_context 'native access', 'google'

    it 'keeps one usage row for all physical requests in an ordinary document change' do
      first_activation
      org.update_columns(ai_quota_credits_override: 1, ai_quota_buffer_override: 0)
      note = create(:note, organisation: org, project:, creator: admin, content: Array.new(100) { |i| "Part #{i} of the note." }.join(' '))
      worker = described_class::Participant.new(authority: verified, place: live.place)
      native_endpoint
      next_operation
      Embeddings::SourceChanges.with(worker) { EmbeddingProcessingJob.new.perform(record_class: Note, record_id: note.id) }
      next_operation
      expect(note.fragments.count).to be > 1
      expect(transfers.size).to eq(note.fragments.count)
      expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[3 * transfers.size, 1]])
      expect(org.ai_quota_ledger.used).to eq(1)
    end
  end

  context 'with an incompatible OpenAI dimension' do
    include_context 'native access', 'openai'

    it 'keeps an invalid model profile out of installation totals' do
      permit
      package.update_columns(embedding_dims: 3072, embedding_model: 'text-embedding-3-small')
      expect_refusal(:invalid_profile) { run_action(:plan, **target) }
      next_operation
      report = described_class::Overview.call { next_operation }
      row = report[:organisations].sole
      expect(row[:reasons]).to include(:invalid_profile)
      expect(row).to include(payer: :invalid, estimate: nil)
    end
  end

  it 'rechecks the receiver after the source and session check, before dispatch' do
    proof = attest
    run_action(:ceiling, limit: 500)
    create(:project_capability, project:, description: 'do not transmit')
    start_build
    at_check = Queue.new
    proceed = Queue.new
    allow_any_instance_of(described_class::Claims).to receive(:held!).and_wrap_original do |original|
      original.call.tap do
        at_check << true
        Timeout.timeout(10) { proceed.pop }
      end
    end
    job = described_class::OperationsJob.new
    allow(job).to receive(:release).and_return(release)
    message = messages_for_job.sole
    worker, pid = in_thread(:building) { job.perform(message) }
    Timeout.timeout(10) { at_check.pop }
    run_action(:revoke, credential_id: credential.id, account_id: proof[:account_id], previous_id: proof[:id])
    proceed << true
    values_of(worker)
    expect(wire.calls).to be_empty
    expect(live.resolve.order.inflight_batch).to be_nil
    expect(org.ai_usages).to be_empty
  ensure
    stop([worker], [pid], proceed)
  end

  it 'reads the receipt and outstanding requests in a single status snapshot' do
    permit
    order = start_build
    worker = described_class::Authority::Verified.new(organisation_id: org.id, release:, worker: described_class::Place.for(order))
    reserved = described_class.new(organisation_id: org.id, authority: worker).execute(:reserve, actor: operator, order:, units: 1, largest: 3)
    read = Queue.new
    proceed = Queue.new
    allow_any_instance_of(described_class::Status).to receive(:report).and_wrap_original do |original|
      original.call.tap do
        read << true
        Timeout.timeout(10) { proceed.pop }
      end
    end
    viewer, pid = in_thread(:status) { operations.call(action: :status, **identity, release:) }
    Timeout.timeout(10) { read.pop }
    transition(:settle, reserved, batch_id: reserved.inflight_batch.fetch('id'), tokens: 0)
    proceed << true
    view = values_of(viewer).sole
    expect(view[:order]).to eq(reserved)
    expect(view[:unsettled]).to eq([reserved])
  ensure
    stop([viewer], [pid], proceed)
  end
end
