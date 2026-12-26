# frozen_string_literal: true

require 'rails_helper'
require_relative 'work_support'
require_relative 'native_support'

RSpec.shared_context 'verified operations' do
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

  def start_build(**options)
    transition(:start, approve_plan(**options))
  end
end
