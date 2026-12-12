# frozen_string_literal: true

require 'rails_helper'

# A removal from a conversation against the acceptance of an invitation the
# removed person still had for it, on two real connections with committed data.
#
# The removal takes the conversation off the invitation under the lock of the
# conversation row (Conversations::EndParticipation). The acceptance waits for
# that lock in the statement that reads the conversations of the invitation, and
# that statement still reads the link as it stood before the removal. Asked again
# under the lock (Conversations::JoinByInvitation#still_sent?), the link is gone:
# the person joins the other conversation of the invitation and not this one.
#
# The removal is held inside its transaction until the example releases it; the
# acceptance is watched by the pid of its backend (LockWaits), never timed with a sleep.
RSpec.describe Actors::RemoveConversationParticipant, 'against an acceptance', :ci_guard do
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
  let(:creator) { member }
  let(:leaver) { member }
  let(:conversation) { conversation_with(creator, leaver) }
  let(:other) { conversation_with(creator) }

  def member
    create(:user).tap do |user|
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
    end
  end

  def conversation_with(*people)
    create(:conversation, creator: people.first).tap do |created|
      people.each { |person| create(:conversation_participant, conversation: created, user: person) }
    end
  end

  def invitation_for(*conversations)
    create(:invitation, organisation: organisation, email: leaver.email, inviter: creator,
                        role: Role.guest_for(organisation), conversation_only: true, sent_at: 1.hour.ago).tap do |sent|
      conversations.each do |each|
        create(:conversation_invitation, invitation: sent, conversation: each, added_by: creator)
      end
    end
  end

  # A run under the tenant (LockWaits#in_thread) that has to succeed.
  def in_thread(name)
    super(name, tenant: organisation) do
      result = yield
      raise "#{name} failed: #{result.errors.inspect}" unless result.success?
    end
  end

  it 'lets the acceptance that waited for the removal join the other conversation, and not this one' do
    invitation = invitation_for(conversation, other)
    ready = Queue.new
    release = Queue.new
    hold(Conversations::EndParticipation, :call, :remove, ready, release)

    removal, removal_pid = in_thread(:remove) do
      described_class.call(conversation: Conversation.find(conversation.id), person: leaver, current_user: creator)
    end
    Timeout.timeout(10) { ready.pop }
    acceptance, acceptance_pid = in_thread(:accept) do
      Actors::AcceptInvitation.new(invitation: Invitation.find(invitation.id), current_user: leaver).call
    end

    # The statement that reads the conversations of the invitation (its text
    # is cut short there: the columns of both tables come first).
    expect(waiting_statement(acceptance_pid)).to match(/\ASELECT "conversation_invitations"\./)

    release << true
    values_of(removal, acceptance)

    expect(Conversation.visible_to(leaver).pluck(:id)).to eq([other.id])
    expect(ConversationPost.where(subject_user_id: leaver.id, system_event: 'invitation_accepted')
                           .pluck(:conversation_id)).to eq([other.id])
  ensure
    stop([removal, acceptance], [removal_pid, acceptance_pid], release)
  end
end
