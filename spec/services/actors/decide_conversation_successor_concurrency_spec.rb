# frozen_string_literal: true

require 'rails_helper'

# Agreeing to a successor against two other writes of the same conversation, on
# two real connections with committed data, in both orders. Every write of a
# proposal takes the conversation row first (FOR NO KEY UPDATE), so they run one
# after the other and neither ends in a deadlock:
#
# * against "+ Person" of the same person: one participant row, and the open
#   proposal ends (decided, or deleted by the new participant row);
# * against a second proposal the job writes: the outcome of one of the two
#   orders, never both a newcomer and an open proposal.
#
# The first of the two is held inside its transaction until the example releases
# it; the second is watched in pg_stat_activity, never timed with a sleep.
RSpec.describe Actors::DecideConversationSuccessor, 'against another write', :ci_guard do
  self.use_transactional_tests = false

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    allow(Conversations::LiveSignal).to receive(:call)
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
    Current.reset
  end

  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:project) { create(:project, organisation: organisation) }
  let(:admin_role) { create(:admin_role, organisation: organisation) }
  let(:ada) { member(projects: [project]) }
  let(:ben) { member }
  let(:cleo) { member(projects: [project]) }
  let(:dora) { member }
  let(:paula) { member(role: admin_role) }
  let(:conversation) do
    create(:conversation, creator: ada, title: 'Budget Nord GmbH').tap do |created|
      [ada, ben].each { |user| create(:conversation_participant, conversation: created, user: user) }
      membership_of(ben).update_columns(active: false) # Ada is alone
    end
  end
  let!(:proposal) do
    create(:conversation_successor_proposal, conversation: conversation, candidate: cleo, proposed_by: paula)
  end

  def member(role: nil, projects: [])
    create(:user).tap do |user|
      create(:membership, user: user, organisation: organisation, role: role || create(:role, organisation: organisation))
      projects.each { |each| create(:project_permission, user: user, project: each, tickets_access: 'read_write') }
    end
  end

  def membership_of(user) = Membership.find_by!(user_id: user.id, organisation_id: organisation.id)

  # A run under the tenant (LockWaits#in_thread).
  def in_thread(name, &) = super(name, tenant: organisation, &)

  def accept_in_thread
    in_thread(:accept) do
      described_class.call(conversation: Conversation.find(conversation.id), proposal_id: proposal.id, decision: :accept,
                           current_user: User.find(ada.id))
    end
  end

  def add_in_thread
    in_thread(:add) do
      Actors::AddConversationParticipant.call(conversation: Conversation.find(conversation.id), person: User.find(cleo.id),
                                              current_user: User.find(ada.id))
    end
  end

  def propose_in_thread
    in_thread(:propose) do
      row = ConversationParticipant.find_by!(conversation_id: conversation.id, user_id: ada.id)
      ApplicationRecord.transaction { ConversationSuccessions.propose!(row, candidate: User.find(dora.id), proposer: User.find(paula.id)) }
    end
  end

  def cleo_rows = ConversationParticipant.where(conversation_id: conversation.id, user_id: cleo.id).count
  def proposals = ConversationSuccessorProposal.where(conversation_id: conversation.id).order(:created_at)

  def expect_conversation_lock_wait(pid)
    expect(waiting_statement(pid)).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)
  end

  describe 'beside "+ Person" of the same person' do
    it 'lets the agreement in first, and refuses the add that waited for it' do
      ready = Queue.new
      release = Queue.new
      hold(Conversations::ReadLeftRow, :call, :accept, ready, release)

      accepting, accepting_pid = accept_in_thread
      Timeout.timeout(10) { ready.pop }
      adding, adding_pid = add_in_thread
      expect_conversation_lock_wait(adding_pid)

      release << true
      accepted, added = values_of(accepting, adding)

      expect(accepted).to be_success
      expect(added.code).to eq(:already_participant)
      expect(cleo_rows).to eq(1)
      expect(proposals.map(&:decision)).to eq(['accepted'])
    ensure
      stop([accepting, adding], [accepting_pid, adding_pid], release)
    end

    it 'lets the add in first, which ends the proposal, and refuses the agreement that waited for it' do
      ready = Queue.new
      release = Queue.new
      hold(Conversations::ReadLeftRow, :call, :add, ready, release)

      adding, adding_pid = add_in_thread
      Timeout.timeout(10) { ready.pop }
      accepting, accepting_pid = accept_in_thread
      expect_conversation_lock_wait(accepting_pid)

      release << true
      added, accepted = values_of(adding, accepting)

      expect(added).to be_success
      expect(accepted.code).to eq(:not_alone)
      expect(cleo_rows).to eq(1)
      expect(proposals).to be_empty
      expect(ConversationPost.where(conversation_id: conversation.id, system_event: described_class::SYSTEM_EVENT)).to be_empty
    ensure
      stop([adding, accepting], [adding_pid, accepting_pid], release)
    end
  end

  describe 'beside a second proposal of the job' do
    it 'lets the agreement in first; the job finds the person not alone any more and writes nothing' do
      ready = Queue.new
      release = Queue.new
      hold(Conversations::ReadLeftRow, :call, :accept, ready, release)

      accepting, accepting_pid = accept_in_thread
      Timeout.timeout(10) { ready.pop }
      proposing, proposing_pid = propose_in_thread
      expect_conversation_lock_wait(proposing_pid)

      release << true
      accepted, proposed = values_of(accepting, proposing)

      expect(accepted).to be_success
      expect(proposed).to be_nil
      expect(cleo_rows).to eq(1)
      expect(proposals.map { |each| [each.candidate_id, each.decision] }).to eq([[cleo.id, 'accepted']])
    ensure
      stop([accepting, proposing], [accepting_pid, proposing_pid], release)
    end

    it 'lets the job in first; the agreement finds its proposal replaced and lets nobody in' do
      ready = Queue.new
      release = Queue.new
      hold(ConversationSuccessorProposal, :create!, :propose, ready, release)

      proposing, proposing_pid = propose_in_thread
      Timeout.timeout(10) { ready.pop }
      accepting, accepting_pid = accept_in_thread
      expect_conversation_lock_wait(accepting_pid)

      release << true
      proposed, accepted = values_of(proposing, accepting)

      expect(proposed&.id).to eq(conversation.id)
      expect(accepted.code).to eq(:proposal_gone)
      expect(cleo_rows).to eq(0)
      expect(proposals.map { |each| [each.candidate_id, each.decision] }).to eq([[dora.id, nil]])
    ensure
      stop([proposing, accepting], [proposing_pid, accepting_pid], release)
    end

    # The job itself, not only the rule it calls: each row is written in a
    # transaction of its own, so the conversation stays locked from the lock to
    # the new proposal, and an agreement waits for it.
    it 'holds the conversation in a run of the job until the new proposal is written' do
      organisation.update!(conversations_enabled: true)
      ready = Queue.new
      release = Queue.new
      hold(ConversationSuccessorProposal, :create!, :job, ready, release)

      running, running_pid = in_thread(:job) { Conversations::SuccessorProposalJob.perform_now(organisation.id, dora.id, paula.id) }
      Timeout.timeout(10) { ready.pop }
      accepting, accepting_pid = accept_in_thread
      expect_conversation_lock_wait(accepting_pid)

      release << true
      accepted = values_of(running, accepting).last

      expect(accepted.code).to eq(:proposal_gone)
      expect(cleo_rows).to eq(0)
      expect(proposals.map { |each| [each.candidate_id, each.decision] }).to eq([[dora.id, nil]])
    ensure
      stop([running, accepting], [running_pid, accepting_pid], release)
    end
  end
end
