# frozen_string_literal: true

require 'rails_helper'

require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'generation billing', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'
  include ActiveSupport::Testing::TimeHelpers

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

  # Liabilities are rows of the register under their own prefix; the ceiling
  # beside them is none. Both limits hold at the amount already committed.
  it 'counts only the liabilities and holds the ceiling and a new approval to the committed amount' do
    budget = described_class::Budget
    expect_refusal(:no_ceiling) { budget.check!(0) }
    [7, 5].each { |units| described_class::Register.write("#{budget::LIABILITY}#{SecureRandom.uuid}", units) }
    expect(budget.committed).to eq(12)
    expect_refusal(:budget) { budget.set!(11) }
    budget.set!(12)
    budget.set!(20)
    expect([budget.committed, described_class::Register.read('ceiling')]).to eq([12, 20])
    budget.check!(8)
    expect_refusal(:ceiling) { budget.check!(9) }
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
    next_operation
    review.decide(organisation: org, user: admin, package: other, token: check.token)
    next_operation
    ordered = review.check(organisation: org, user: admin, package: other)
    expect(ordered.estimate.credits).to eq(2)
    expect(wire.calls).to be_empty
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

  context 'metering a multi-fragment document' do
    include_context 'native access', 'google'

    %i[approval cancellation].each do |change|
      it "keeps the paid document and search answers across #{change} before start" do
        original = first_activation
        part = ticket_text('one')
        next_operation
        other = publish('vectors-second')
        order = customer_order(other) if change == :cancellation
        place = live.place
        on_transfer do
          if change == :approval
            order = customer_order(other)
          else
            transition(:abort, order, reason: 'operator')
          end
          next_operation
          native_answer(0)
        end
        write = lambda do
          next_operation
          described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [part.id], place:)
        end
        expect(write.call).to eq([part.id])
        expect(write.call).to eq([part.id])
        expect(filed(original.target_generation_id).size).to eq(1)
        expect(transfers.size).to eq(1)

        # The reverse transition happens during a query on the same reader.
        on_transfer do
          if change == :approval
            transition(:abort, order, reason: 'operator')
          else
            customer_order(other)
          end
          next_operation
          native_answer(0)
        end
        next_operation
        reader = search_index(verified)
        query = reader.embed('query', org)
        next_operation
        expect(reader.nearest(embeddable_type: 'Fragment', organisation: org, query_vector: query, limit: 1).sole.record.id).to eq(part.id)
        expect(transfers).to eq([native.request(marker)] * 2)
        expect(org.ai_usages.pluck(:credits_used)).to eq([1, 1])
      end
    end

    it 'discards a paid ordinary answer when a build both started and ended during its request' do
      original = first_activation
      part = ticket_text('one')
      other = publish('vectors-second')
      on_transfer do
        started = transition(:start, customer_order(other))
        transition(:abort, started, reason: 'operator')
        next_operation
        native_answer(0)
      end
      next_operation
      expect_refusal(:stale) do
        described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [part.id])
      end
      expect(filed(original.target_generation_id)).to be_empty
      expect(transfers.size).to eq(1)
      expect(org.ai_usages.pluck(:credits_used)).to eq([1])
    end

    it 'does not buy the same document again when its paid answer overlaps an unrelated build request' do
      arrived = Queue.new
      proceed = Queue.new
      first_activation
      fragments = [ticket_text('one'), ticket_text('two')].sort_by(&:fragmentable_id)
      order = transition(:start, customer_order(publish('vectors-second')))
      scan_batches_apart
      bodies = sent_bodies
      writer = result = nil
      on_transfer do
        if current_run == :writer
          arrived << true
          Timeout.timeout(10) { proceed.pop }
        elsif result.nil?
          proceed << true
          result = values_of(writer).sole
        end
        native_answer(0)
      end
      writer, pid = in_thread(:writer, answering: described_class::Refused) do
        described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [fragments.last.id])
      end
      Timeout.timeout(10) { arrived.pop }
      perform_build
      next_operation
      expect(bodies.flat_map { |body| texts_of(body) }).to match_array(%w[one two])
      expect(transfers).to eq([native.request(marker, name: 'vectors-second')] * 2)
      expect(org.ai_usages.pluck(:credits_used)).to eq([1, 1])
      expect(org.ai_quota_ledger.used).to eq(2)
      expect(result).to eq([fragments.last.id])
      expect(filed(order.target_generation_id).size).to eq(2)
    ensure
      stop([writer], [pid], proceed)
    end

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

  it 'settles a lost response at the credit price and block size reserved before the tariff changed' do
    first_activation
    access = run_action(:inspect_access, credential_id: credential.id)
    run_action(:confirm, **access, tokens_per_input: 8192, account_id: live.resolve.active.recipient.fetch('account_id'), same_account: true)
    create(:project_capability, project:, description: 'delayed receipt')
    transition(:start, customer_order)
    wire.on_request = ->(_) { raise Net::ReadTimeout }
    perform_build
    waiting = live.resolve.order
    expect(waiting).to have_attributes(state: 'paused', reserved_units: 9)
    expect(org.ai_usages).to be_empty
    registry = Lalabase::Llm::ActionRegistry
    stub_const('Lalabase::Llm::ActionRegistry::ACTIONS', registry::ACTIONS.merge(registry::DOCUMENT_INDEXING => { credits: 3, per_tokens: 500 }))
    args = { batch_id: waiting.inflight_batch.fetch('id'), tokens: 1001 }
    settled = transition(:settle, waiting, **args)
    expect(settled.inflight_batch).to be_nil
    expect_refusal(:stale) { transition(:settle, waiting, **args) }
    expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[1001, 2]])
    expect(org.ai_quota_ledger.used).to eq(2)
    expect(wire.calls.size).to eq(1)
  end

  it 'pauses when the last text spends the last credit and can later finish without another request' do
    first_activation
    org.update_columns(ai_quota_credits_override: 1, ai_quota_buffer_override: 0)
    create(:project_capability, project:, description: 'the only missing text')
    transition(:start, customer_order)
    perform_build
    waiting = live.resolve.order
    expect(org.ai_quota_ledger.used).to eq(1)
    expect(waiting).to have_attributes(state: 'paused', reason: 'quota', reserved_units: 1, limit_units: 1)
    expect_refusal(:quota) { transition(:resume, waiting) }
    org.update_column(:ai_quota_credits_override, 2)
    expect(live.resolve.action).to eq(:resume)
    expect(messages_for_job.size).to eq(1)
    resumed = transition(:resume, waiting)
    expect(messages_for_job.size).to eq(1)
    expect(live.resolve.build.reason).to eq(:budget)
    expect(hand_over(resumed).state).to eq('completed')
    expect(wire.calls.size).to eq(1)
    expect(org.ai_quota_ledger.used).to eq(1)
  end

  it 'uses the month of the reservation when a lost response is reconciled in a new month' do
    first_activation
    create(:project_capability, project:, description: 'confirmed in previous month')
    transition(:start, customer_order)
    wire.on_request = ->(_) { raise Net::ReadTimeout }
    perform_build
    waiting = live.resolve.order
    expect(waiting.inflight_batch).to be_present
    earlier = Time.current
    next_month = earlier.next_month.beginning_of_month + 1.day
    travel_to(next_month) do
      transition(:settle, waiting, batch_id: waiting.inflight_batch.fetch('id'), tokens: 10)
      expect(org.ai_usages.count).to eq(1)
      expect(org.ai_quota_ledger.used).to eq(0)
      expect(Lalabase::Llm::QuotaLedger.for(org, now: earlier).used).to eq(1)
    end
  end

  context 'quoting OpenAI text and byte limits simultaneously' do
    include_context 'native access', 'openai'

    it 'counts each split within the original hundred-input groups when rounding customer credits' do
      first_activation
      access = run_action(:inspect_access, credential_id: credential.id)
      run_action(:confirm, **access, tokens_per_input: 8192, account_id: live.resolve.active.recipient.fetch('account_id'), same_account: true)
      items = Array.new(101) { |i| { organisation_id: org.id, project_id: project.id, name: "item #{i}", description: 'x' * 4001 } }
      ProjectCapability.insert_all!(items)
      next_operation
      proposed = live.preview(actor: admin, kind: 'selection', tier_key: 'fast', scope: 'full', keep_source: true, package_id: publish('second').id)
      expect(proposed.price.estimated_units).to eq(104)
      next_operation
      transition(:start, live.approve(offer: proposed, actor: admin))
      scan_batches_apart
      requests = native_endpoint
      perform_build
      expect(requests.map(&:size)).to eq([74, 26, 1])
      expect(org.ai_usages.count).to eq(3)
    end
  end

  it 'allows a complete target to proceed when the final pending source disappeared during a paid request' do
    credential.update_column(:embedding_cost_per_1m_cents, 2)
    permit
    source = ticket_text('pending').fragmentable
    create(:project_capability, project:, description: 'sent input')
    start_build(limit: 20)
    observe_during_transfer do
      participant = described_class::Participant.new(authority: verified)
      Embeddings::SourceChanges.with(participant) { source.destroy! }
    end
    expect(wire.calls.size).to eq(1)
    expect(live.resolve.order).to have_attributes(state: 'building', reason: nil, reserved_units: 20)
    expect(hand_over(live.resolve.order).state).to eq('completed')
    expect(wire.calls.size).to eq(1)
  end

  it 'pauses for budget if the last paid answer cannot cover a changed source' do
    credential.update_column(:embedding_cost_per_1m_cents, 2)
    permit
    source = create(:project_capability, project:, description: 'old')
    order = start_build(limit: 20)
    observe_during_transfer do
      participant = described_class::Participant.new(authority: verified)
      Embeddings::SourceChanges.with(participant) { source.update!(description: 'new') }
    end
    expect(wire.calls.size).to eq(1)
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(live.resolve.order).to have_attributes(state: 'paused', reason: 'budget', reserved_units: 20, inflight_batch: nil)
    expect(live.resolve.action).to eq(:abort)
  end

  it 'keeps the final reserved request and the stock check distinct from a budget pause' do
    first_activation
    access = run_action(:inspect_access, credential_id: credential.id)
    run_action(:confirm, **access, tokens_per_input: 8192, account_id: live.resolve.active.recipient.fetch('account_id'), same_account: true)
    org.update_columns(ai_quota_credits_override: 4, ai_quota_buffer_override: 0)
    create(:project_capability, project:, description: 'only input')
    review = described_class::Review.new(organisation_id: org.id, authority: verified)
    transition(:start, customer_order)
    during = nil
    observe_during_transfer { during = review.overview(organisation: org.reload) }
    next_operation
    after = review.overview(organisation: org.reload)
    expect(live.resolve.order).to have_attributes(state: 'building', reserved_units: 9, limit_units: 9)
    expect(live.resolve.action).to eq(:ready)
    expect(hand_over(live.resolve.order).state).to eq('completed')
    expect(wire.calls.size).to eq(1)
    aggregate_failures do
      expect(during).to have_attributes(state: :building, reason: :in_flight, next_step: :building)
      expect(after).to have_attributes(state: :building, reason: nil, next_step: :building)
    end
  end

  context 'with two Vertex predictions for a single paid input' do
    include_context 'native access', 'google'

    before do
      first_activation
      on_transfer { native_answer(0, 0, tokens: 7) }
    end

    it 'rejects the search response but still charges the reported usage once' do
      expect { search_index(verified).embed('question', org) }.to raise_error(Lalabase::Llm::Provider::Error)
      expect(transfers.size).to eq(1)
      expect(org.ai_usages.pluck(:tokens_used, :credits_used, :action)).to eq([[7, 1, 'semantic_search']])
      expect(org.ai_quota_ledger.used).to eq(1)
    end

    it 'charges the document once and stores no vector' do
      fragment = note_text('first input')
      expect_refusal(:invalid_answer) do
        described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [fragment.id])
      end
      expect(transfers.size).to eq(1)
      expect(stored(live.resolve.reader.generation_id)).to be_empty
      expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[7, 1]])
      expect(org.ai_quota_ledger.used).to eq(1)
    end

    it 'settles a known bill on the customer build without storing or retrying the bad answer' do
      create(:project_capability, project:, description: 'build input')
      order = transition(:start, customer_order)
      perform_build
      expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
      expect(transfers.size).to eq(1)
      expect(live.resolve.order).to have_attributes(state: 'paused', inflight_batch: nil)
      expect { perform_build }.not_to change(wire.calls, :size)
      expect(org.ai_usages.pluck(:tokens_used, :credits_used)).to eq([[7, 1]])
      expect(org.ai_quota_ledger.used).to eq(1)
    end

    it 'settles the operator request and leaves the customer quota intact' do
      run_action(:ceiling, limit: 1000)
      create(:project_capability, project:, description: 'build input')
      order = start_build(kind: 'operator', package_id: publish('second').id)
      perform_build
      expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
      expect(transfers.size).to eq(1)
      expect(live.resolve.order).to have_attributes(state: 'paused', inflight_batch: nil)
      events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value).map { |entry| JSON.parse(entry) }
      settlement = events.select { |e| e['action'] == 'settle' }.sole
      expect(settlement).to include('tokens' => 7, 'unit' => 'micro_eur', 'amount' => 1)
      expect(org.ai_usages).to be_empty
      expect(org.ai_quota_ledger.used).to eq(0)
    end
  end
end
