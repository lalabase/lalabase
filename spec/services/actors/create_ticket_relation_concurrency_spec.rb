# frozen_string_literal: true

require 'rails_helper'

# Two writers at the same time (doc/ticket_relations_plan.md, revision 4, §3.2 and §12). Each
# would find no cycle on its own and together they would close one. The advisory lock per
# organisation in Actors::CreateTicketRelation makes the second writer wait until the first
# has committed, and then its cycle check sees the first edge.
#
# Two real database connections and committed data: a spy would only prove that the lock is
# called. The first writer is held right after its cycle check, inside its transaction; the
# second must then be seen WAITING on an advisory lock, asked by the pid of its backend
# (LockWaits). Without the lock it would not wait, and both writes would go through.
RSpec.describe 'Concurrent ticket relations' do
  self.use_transactional_tests = false

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
  end

  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }

  def tickets(count)
    ActsAsTenant.with_tenant(organisation) do
      projects = create_list(:project, 2, organisation: organisation)
      Array.new(count) { |index| create(:ticket, project: projects[index % 2]) }
    end
  end

  def link_in_thread(name, source, target)
    in_thread(name, tenant: organisation) do
      Actors::CreateTicketRelation.call(ticket: source, other_ticket: target, kind: 'blocks', current_user: user)
    end
  end

  # The first writer is held after the answer of its cycle check, until `release` is fed.
  def race(first_edge, second_edge)
    ready = Queue.new
    release = Queue.new
    hold(Tickets::CycleCheck, :call, :first, ready, release)
    first, first_pid = link_in_thread(:first, *first_edge)
    Timeout.timeout(10) { ready.pop }
    second, second_pid = link_in_thread(:second, *second_edge)
    waited = waiting_lock_kind(second_pid) == 'advisory'
    release << true
    [waited, [first, second].map { |thread| thread.join(10)&.value }]
  ensure
    stop([first, second], [first_pid, second_pid], release)
  end

  def relation_pairs
    ActsAsTenant.with_tenant(organisation) { TicketRelation.pluck(:source_ticket_id, :target_ticket_id) }
  end

  it 'lets exactly one of A -> B and B -> A through' do
    a, b = tickets(2)

    waited, (first, second) = race([a, b], [b, a])

    expect(waited).to be(true)
    expect(first).to be_success
    expect(second).not_to be_success
    expect(second.code).to eq(:cycle)
    expect(relation_pairs).to eq([[a.id, b.id]])
  end

  it 'lets exactly one of two edges through that share no ticket but close a ring of four' do
    a, b, c, d = tickets(4)
    ActsAsTenant.with_tenant(organisation) do
      TicketRelation.create!(source_ticket: b, target_ticket: c, relation_type: :blocks)
      TicketRelation.create!(source_ticket: d, target_ticket: a, relation_type: :precedes)
    end

    waited, (first, second) = race([a, b], [c, d])

    expect(waited).to be(true)
    expect(first).to be_success
    expect(second.code).to eq(:cycle)
    expect(relation_pairs).to contain_exactly([b.id, c.id], [d.id, a.id], [a.id, b.id])
  end
end
