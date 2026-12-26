# frozen_string_literal: true

require 'rails_helper'

require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'generation recovery', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'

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

  context 'after customer confirmation' do
    let(:destination) { publish('another') }
    let(:terms) do
      destination.referenced_credentials.index_with do |item|
        create(:ai_credential_contract, ai_credential: item, training_usage: 'excluded', retention_policy: 'limited', retention_days: 7)
      end
    end

    before do
      first_activation
      terms
      clear_enqueued_jobs
    end

    it 'requires new consent if the training agreement changes before start' do
      order = customer_order(destination)
      terms.fetch(credential).update!(training_usage: 'used')
      expect_refusal(:stale) { transition(:start, order) }
      expect(live.resolve.order).to eq(order)
      expect(messages_for_job).to be_empty
      expect(wire.calls).to be_empty
      transition(:abort, order, reason: 'operator')
      expect(transition(:start, customer_order(destination)).state).to eq('building')
    end

    it 'checks the whole package again before sending a build or a new edit' do
      create(:project_capability, project:, description: 'old')
      transition(:start, customer_order(destination))
      terms.except(credential).values.first.update!(retention_days: 90)
      input = ticket_text('new')
      expect(live.resolve.writer.reason).to eq(:stale)
      expect_refusal(:stale) do
        described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
      end
      perform_build
      expect(wire.calls).to be_empty
      expect(org.ai_usages).to be_empty
      expect(live.resolve.order.state).to eq('paused')
    end

    it 'stops after the final source check when another connection changes the terms' do
      create(:project_capability, project:, description: 'one')
      transition(:start, customer_order(destination))
      contract = terms.fetch(credential)
      changed = false
      allow_any_instance_of(described_class::Shipment).to receive(:still_open!).and_wrap_original do |check, *args|
        check.call(*args).tap do
          peer, pid = in_thread(:terms) { AiCredentialContract.find(contract.id).update!(retention_days: 90) }
          expect(pid).not_to eq(backend_pid)
          changed = values_of(peer).sole
        end
      end
      perform_build
      expect(changed).to be(true)
      expect(live.resolve.order).to have_attributes(state: 'paused', inflight_batch: nil)
      expect(org.ai_usages).to be_empty
      expect(wire.calls).to be_empty
    end

    it 'refuses a change of terms during the last inventory check' do
      current = live.resolve.activation_id
      ready = transition(:ready, transition(:start, customer_order(destination)))
      allow_any_instance_of(described_class::Completeness).to receive(:verify!).and_wrap_original do |verify, *args, **keys|
        verify.call(*args, **keys).tap do
          terms.fetch(credential).update!(training_usage: 'used') unless db.select_value('SHOW transaction_read_only') == 'on'
        end
      end
      expect_refusal(:stale) { transition(:complete, ready) }
      expect(live.resolve.activation_id).to eq(current)
      expect(wire.calls).to be_empty
    end
  end

  it 'settles a known bill once and pauses without storing vectors when the release closes during HTTP' do
    first_activation
    create(:project_capability, project:, description: 'one')
    started = transition(:start, customer_order)
    wire.on_request = lambda do |_|
      allow(release).to receive(:call).and_return(false)
      nil
    end
    perform_build
    waiting = live.resolve.order
    expect(waiting).to have_attributes(state: 'paused', inflight_batch: nil, reason: 'interrupted')
    expect(stored(started.target_generation_id, type: 'ProjectCapability')).to be_empty
    allow(release).to receive(:call).and_return(true)
    perform_build
    expect(live.resolve.order).to eq(waiting)
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
    expect(wire.calls.size).to eq(1)
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value).map { |value| JSON.parse(value) }
    bills = events.select { |event| event['action'] == 'settle' && event.dig('actual', 'id') == waiting.id }
    expect(bills.sole).to include('actor_kind' => 'worker', 'approved_by_id' => admin.id, 'tokens' => 3)
  end

  it 'keeps a timeout during release loss open for explicit reconciliation' do
    first_activation
    create(:project_capability, project:, description: 'one')
    transition(:start, customer_order)
    wire.on_request = lambda do |_|
      allow(release).to receive(:call).and_return(false)
      raise Net::ReadTimeout
    end
    perform_build
    waiting = live.resolve.order
    expect(waiting.state).to eq('paused')
    expect(org.ai_usages).to be_empty
    args = { batch_id: waiting.inflight_batch.fetch('id'), tokens: 3 }
    expect_refusal(:closed) { transition(:settle, waiting, **args) }
    allow(release).to receive(:call).and_return(true)
    transition(:settle, waiting, **args)
    expect_refusal(:stale) { transition(:settle, waiting, **args) }
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
    expect(wire.calls.size).to eq(1)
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

  it 'rechecks the receiver after the session check, before dispatch' do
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

  it 'identifies the worker that paused a customer order independently of its approver and operator' do
    first_activation
    create(:project_capability, project:, description: 'new input')
    transition(:start, customer_order)
    wire.on_request = ->(_) { raise Net::ReadTimeout }
    perform_build
    waiting = live.resolve.order
    expect(waiting.state).to eq('paused')
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value).map { |value| JSON.parse(value) }
    events.select! { |event| event.dig('actual', 'id') == waiting.id }
    expect(events.find { |event| event['action'] == 'start' }.fetch('actor_id')).to eq(operator.id)
    expect(events.find { |event| event['action'] == 'approve' }.fetch('actor_id')).to eq(admin.id)
    automatic = events.select { |event| %w[reserve pause].include?(event['action']) }
    expect(automatic.size).to eq(2)
    expect(automatic).to all(include('actor_kind' => 'worker', 'approved_by_id' => admin.id))
    expect(automatic.pluck('actor_id').compact).to be_empty
  end

  context 'cross-connection recovery checks' do
    def read_activation_from_peer(expected)
      peer, pid = in_thread(:inspector) { live.resolve.activation_id }
      expect(pid).not_to eq(backend_pid)
      expect(values_of(peer).sole).to eq(expected.id)
    ensure
      stop([peer], [pid], nil)
    end

    it 'keeps the previous activation when the enqueuer dies before inserting the message' do
      original = first_activation
      run_action(:ceiling, limit: 5000)
      order = approve_plan(kind: 'operator', package_id: publish('second').id)
      arrived = Queue.new
      release_queue = Queue.new
      allow(described_class::OperationsJob).to receive(:build) do |_|
        arrived << true
        Timeout.timeout(10) { release_queue.pop }
        raise IOError
      end
      caller_thread, pid = in_thread(:caller, answering: described_class::Refused) { operations.call(action: :start, order:, **identity, release:) }
      Timeout.timeout(10) { arrived.pop }
      expect(pid).not_to eq(backend_pid)
      expect(live.resolve.activation_id).to eq(original.id)
      expect(live.resolve.order.state).to eq('building')
      expect(messages_for_job).to be_empty
      release_queue << true
      expect(values_of(caller_thread).sole.reason).to eq(:failed)
      expect_refusal(:stale) { transition(:start, order) }
      expect(messages_for_job).to be_empty
      expect(wire.calls).to be_empty
      read_activation_from_peer(original)
    ensure
      stop([caller_thread], [pid], release_queue)
    end

    it 'does not duplicate a live request or authorize a second over budget' do
      first = first_activation
      run_action(:ceiling, limit: 5000)
      ticket_text('small')
      create(:project_capability, project:, description: 'another')
      start_build(kind: 'operator', limit: 20, package_id: publish('other').id)
      observe_during_transfer do
        waiting = live.resolve.order
        expect(waiting.inflight_batch).to be_present
        expect(waiting.reserved_units).to eq(20)
        expect { perform_build }.not_to change(wire.calls, :size)
        expect(live.resolve.order).to eq(waiting)
        expect(live.resolve.activation_id).to eq(first.id)
      end
      expect(live.resolve.order).to have_attributes(state: 'paused', reason: 'budget', reserved_units: 20)
      expect(wire.calls.size).to eq(1)
      expect(org.ai_usages).to be_empty
      read_activation_from_peer(first)
    end

    it 'distinguishes a new order for the same triple and returns over two switches' do
      original = first_activation
      read_activation_from_peer(original)
      run_action(:ceiling, limit: 5000)
      create(:project_capability, project:, description: 'item')
      intermediate = publish('another')
      start_build(kind: 'operator', package_id: intermediate.id)
      observe_during_transfer { expect(live.resolve.activation_id).to eq(original.id) }
      second = hand_over(live.resolve.order)
      read_activation_from_peer(second)
      start_build(kind: 'operator', package_id: package.id)
      observe_during_transfer { expect(live.resolve.activation_id).to eq(second.id) }
      third = hand_over(live.resolve.order)
      expect(third.target_generation_id).not_to eq(original.target_generation_id)
      read_activation_from_peer(third)
      start_build(**returning(original, scope: 'delta'))
      observe_during_transfer { expect(live.resolve.activation_id).to eq(third.id) }
      fourth = hand_over(live.resolve.order)
      expect(fourth.target_generation_id).to eq(original.target_generation_id)
      expect(fourth.id).not_to eq(original.id)
      read_activation_from_peer(fourth)
      expect(wire.calls.size).to eq(3)
      expect(org.ai_usages).to be_empty
    end
  end

  [0, 2].each do |rate|
    it "does not dispatch a note withdrawn during the final session check at rate #{rate}" do
      credential.update_column(:embedding_cost_per_1m_cents, rate)
      permit
      source = note_text('Text.').fragmentable
      order = start_build(limit: 20)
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
      participant = described_class::Participant.new(authority: verified)
      Embeddings::SourceChanges.with(participant) { source.update!(create_embeddings: false) }
      expect(source.reload.create_embeddings).to be(false)
      proceed << true
      values_of(worker)
      expect(wire.calls).to be_empty
      expect(live.resolve.order.inflight_batch).to be_nil
      expect(stored(order.target_generation_id, type: 'Fragment')).to be_empty
      expect(org.ai_usages).to be_empty
      expect(live.resolve.order).to have_attributes(state: 'building', reason: nil, reserved_units: rate * 10)
      expect(hand_over(live.resolve.order).state).to eq('completed')
    ensure
      stop([worker], [pid], proceed)
    end
  end

  %i[access source].each do |change|
    it "serializes withdrawal of the #{change} with the final source and recipient decision" do
      proof = attest
      run_action(:ceiling, limit: 500)
      source = note_text('Text.').fragmentable
      order = start_build
      reading = Queue.new
      proceed = Queue.new
      withdrawn = Queue.new
      allow_any_instance_of(described_class::Shipment).to receive(:still_open!).and_wrap_original do |original, *args|
        reading << true
        Timeout.timeout(10) { proceed.pop }
        original.call(*args)
      end
      wire.on_request = lambda do |_|
        expect(db.transaction_open?).to be(false)
        Timeout.timeout(10) { withdrawn.pop }
        nil
      end
      job = described_class::OperationsJob.new
      allow(job).to receive(:release).and_return(release)
      message = messages_for_job.sole
      worker, pid = in_thread(:building) { job.perform(message) }
      Timeout.timeout(10) { reading.pop }
      revoker, other_pid = in_thread(:withdrawing, tenant: org) do
        if change == :access
          operations.call(action: :revoke, **identity, release:, credential_id: credential.id, account_id: proof[:account_id], previous_id: proof[:id])
        else
          participant = described_class::Participant.new(authority: verified)
          Embeddings::SourceChanges.with(participant) { source.update!(create_embeddings: false) }
        end
        withdrawn << true
      end
      waits_for_decision = waiting_for_lock?(other_pid, within: 3)
      values_of(revoker) unless waits_for_decision
      proceed << true
      values_of(worker, revoker)
      expect(wire.calls.size).to eq(waits_for_decision ? 1 : 0)
      expect(waits_for_decision).to be(true)
      expect(stored(order.target_generation_id, type: 'Fragment')).to be_empty
      expect(live.resolve.order.inflight_batch).to be_nil
      expect(org.ai_usages).to be_empty
    ensure
      withdrawn&.push(true)
      stop([worker, revoker], [pid, other_pid], proceed)
    end
  end

  context 'with a Vertex OAuth exchange' do
    include_context 'native access', 'google'

    it 'orders the access decision before concurrent revocation without holding locks during OAuth' do
      proof = attest
      run_action(:ceiling, limit: 500)
      create(:project_capability, project:, description: 'private')
      order = start_build
      reading = Queue.new
      proceed = Queue.new
      withdrawn = Queue.new
      allow_any_instance_of(Lalabase::Llm::GoogleVertexProvider).to receive(:fresh_access_token).and_wrap_original do |original|
        Thread.current[:checking_oauth] = true
        original.call
      ensure
        Thread.current[:checking_oauth] = false
      end
      stopped = false
      allow_any_instance_of(described_class::Attestation).to receive(:current).and_wrap_original do |original|
        if Thread.current[:checking_oauth] && !stopped
          stopped = true
          reading << true
          Timeout.timeout(10) { proceed.pop }
        end
        original.call
      end
      wire.on_request = lambda do |call|
        expect(db.transaction_open?).to be(false)
        Timeout.timeout(10) { withdrawn.pop } if call.last == 'mint'
        nil
      end
      job = described_class::OperationsJob.new
      allow(job).to receive(:release).and_return(release)
      message = messages_for_job.sole
      worker, pid = in_thread(:building) { job.perform(message) }
      Timeout.timeout(10) { reading.pop }
      revoker, other_pid = in_thread(:withdrawing, tenant: org) do
        operations.call(action: :revoke, **identity, release:, credential_id: credential.id, account_id: proof[:account_id], previous_id: proof[:id])
        withdrawn << true
      end
      waits_for_decision = waiting_for_lock?(other_pid, within: 3)
      values_of(revoker) unless waits_for_decision
      proceed << true
      values_of(worker, revoker)
      expect(mints).to eq(waits_for_decision ? 1 : 0)
      expect(waits_for_decision).to be(true)
      expect(transfers).to be_empty
      expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
      expect(live.resolve.order.inflight_batch).to be_nil
      expect(org.ai_usages).to be_empty
    ensure
      withdrawn&.push(true)
      stop([worker, revoker], [pid, other_pid], proceed)
    end
  end

  it 'does not let a duplicate take the build lock before the accepted worker starts' do
    permit
    create(:project_capability, project:, description: 'private')
    order = start_build
    message = messages_for_job.sole
    job, duplicate = Array.new(2) { described_class::OperationsJob.new.tap { |j| allow(j).to receive(:release).and_return(release) } }
    accepted = Queue.new
    resume = Queue.new
    duplicate_status = Queue.new
    finish_duplicate = Queue.new
    allow(SystemSetting).to receive(:insert).and_wrap_original do |original, *args, **options|
      original.call(*args, **options).tap do |result|
        if result.rows.any? && args.first[:key].include?(':attempt:')
          accepted << true
          Timeout.timeout(10) { resume.pop }
        end
      end
    end
    allow(described_class::Claims).to receive(:alone).and_wrap_original do |original, **args, &work|
      original.call(**args) do |claim|
        if current_run == :duplicate
          duplicate_status << :locked
          Timeout.timeout(10) { finish_duplicate.pop }
        end
        work.call(claim)
      end
    end
    worker, pid = in_thread(:worker) { job.perform(message) }
    Timeout.timeout(10) { accepted.pop }
    other, other_pid = in_thread(:duplicate) do
      duplicate.perform(message)
      duplicate_status << :done
    end
    Timeout.timeout(10) { duplicate_status.pop }
    resume << true
    values_of(worker)
    finish_duplicate << true
    values_of(other)
    expect(live.resolve.order).to have_attributes(state: 'building', reason: nil)
    expect(wire.calls.size).to eq(1)
    expect(stored(order.target_generation_id, type: 'ProjectCapability').size).to eq(1)
  ensure
    resume&.push(true)
    stop([worker, other], [pid, other_pid], finish_duplicate)
  end
end
