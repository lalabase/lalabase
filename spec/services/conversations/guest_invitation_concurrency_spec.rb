# frozen_string_literal: true

require 'rails_helper'

# Two conversations started at the same moment that name the same new address, on two
# real connections with committed data. Conversations::GuestInvitation holds each address
# of the organisation for the rest of the transaction before it looks for an invitation
# (a lock that is the transaction's, taken in the order of the addresses), so the second
# start waits there and then finds the invitation the first one made: one invitation,
# linked to both conversations, one mail. Without it both looked, both found nothing, and
# the address got two invitations and two mails, one of which only one conversation knew.
#
# The first start is held inside its transaction, right after its invitation was made,
# until the example releases it. The second start is watched by the pid of its backend
# (LockWaits), never timed with a sleep.
#
# Likewise "Erneut einladen" while the person accepts: the acceptance holds the invitation
# and joins the conversation, the resend waits on the invitation and then reads the row of
# the conversation again. Accepted while its period there ran, the row waits for nobody:
# nothing is sent, and the conversation does not wait again for somebody who takes part.
RSpec.describe Conversations::GuestInvitation, 'two writes of one address at once', :ci_guard do
  self.use_transactional_tests = false

  around { |example| with_test_queue_adapter { example.run } }

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
    Actors::BaseActor.name # Actors::ActorError is defined in base_actor.rb
    ActsAsTenant.current_tenant = organisation
    allow(Conversations::LiveSignal).to receive(:call)
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
    Current.reset
  end

  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:first_writer) { member }
  let(:second_writer) { member }
  let(:address) { 'gast.neu@example.com' }

  def member
    create(:user).tap do |user|
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
    end
  end

  def start_in_thread(writer, name)
    in_thread(name, tenant: organisation) do
      result = Actors::StartConversation.call(organisation: organisation, current_user: writer,
                                              params: { invite_emails: [address], body: "Von #{name}." })
      raise "start #{name} failed: #{result.errors.inspect}" unless result.success?

      result.resource.id
    end
  end

  # Holds run :a right after it made its invitation, inside the transaction of the
  # start, until `release` is fed.
  def hold_run_a(ready, release)
    hold(Invitation, :create!, :a, ready, release)
  end

  def invitation_mails
    ActiveJob::Base.queue_adapter.enqueued_jobs.count do |job|
      job[:job] <= ActionMailer::MailDeliveryJob && job[:args].first == 'InvitationMailer'
    end
  end

  it 'lets the second start wait on the address and link the invitation the first one made' do
    [first_writer, second_writer]
    # The guest role stands already: its first making is not what this example is about.
    Role.guest_for(organisation)
    ready = Queue.new
    release = Queue.new
    hold_run_a(ready, release)

    first, first_pid = start_in_thread(first_writer, :a)
    Timeout.timeout(10) { ready.pop }
    second, second_pid = start_in_thread(second_writer, :b)

    expect(waiting_statement(second_pid)).to match(/pg_advisory_xact_lock/)

    release << true
    first_id, second_id = values_of(first, second)

    invitations = Invitation.where(email: address).to_a
    expect(invitations.size).to eq(1)
    expect(ConversationInvitation.where(invitation_id: invitations.first.id).pluck(:conversation_id))
      .to contain_exactly(first_id, second_id)
    expect(invitation_mails).to eq(1)
  ensure
    stop([first, second], [first_pid, second_pid], release)
  end

  # A write takes its moment once it holds the address: one that waited there behind
  # another write of the address never sets the invitation back behind the row that
  # write gave it (the invitation's sent_at is the newest of its rows': its token works
  # while one of their periods runs). The second start is held after it began, before it
  # asks for the address, while the first one runs to its end.
  it 'never sets the sent_at of an invitation back behind a row another write gave it' do
    [first_writer, second_writer]
    Role.guest_for(organisation)
    arrived = Queue.new
    go_on = Queue.new
    allow_any_instance_of(described_class).to receive(:hold_addresses).and_wrap_original do |original, *arguments|
      if current_run == :b
        arrived << true
        go_on.pop
      end
      original.call(*arguments)
    end

    second, second_pid = start_in_thread(second_writer, :b)
    Timeout.timeout(10) { arrived.pop }
    first, first_pid = start_in_thread(first_writer, :a)
    raise 'the first start did not end' unless first.join(20)

    go_on << true
    raise 'the second start did not end' unless second.join(20)

    invitation = Invitation.find_by!(email: address)
    expect(invitation.sent_at).to eq(ConversationInvitation.where(invitation_id: invitation.id).maximum(:sent_at))
  ensure
    stop([first, second], [first_pid, second_pid], go_on)
  end

  # A conversation of `writer` that waits for `address`, invited an hour ago.
  def waiting_for_address(writer)
    conversation = create(:conversation, organisation: organisation, creator: writer)
    create(:conversation_participant, conversation: conversation, user: writer)
    invitation = create(:invitation, organisation: organisation, email: address, inviter: writer, conversation_only: true,
                                     role: Role.guest_for(organisation), sent_at: 1.hour.ago)
    create(:conversation_invitation, conversation: conversation, invitation: invitation, added_by: writer)
    [conversation, invitation]
  end

  # The acceptance of `invitation` by a new account, held inside its transaction right
  # after it joined the conversations, until `release` is fed.
  def accept_in_thread(invitation, ready, release)
    hold(Conversations::JoinByInvitation, :call, :accept, ready, release)
    in_thread(:accept, tenant: organisation) do
      result = Actors::AcceptInvitation.new(invitation: Invitation.find(invitation.id), current_user: nil,
                                            password: 'securePassword1!', password_confirmation: 'securePassword1!',
                                            first_name: 'Klara', last_name: 'Kundin').call
      raise "the acceptance failed: #{result.errors.inspect}" unless result.success?
    end
  end

  def resend_in_thread(conversation, invitation, writer)
    in_thread(:resend, tenant: organisation) do
      Actors::ResendConversationInvitation.call(conversation: Conversation.find(conversation.id),
                                                invitation_id: invitation.id, current_user: writer)
    end
  end

  it 'lets a resend that waited on an acceptance send nothing where the acceptance joined the conversation' do
    conversation, invitation = waiting_for_address(first_writer)
    ready = Queue.new
    release = Queue.new

    accepting, accepting_pid = accept_in_thread(invitation, ready, release)
    Timeout.timeout(10) { ready.pop }
    resending, resending_pid = resend_in_thread(conversation, invitation, first_writer)

    expect(waiting_statement(resending_pid)).to match(/FROM "invitations"/)

    release << true
    values_of(accepting, resending)

    expect(Invitation.where(email: address).pluck(:id)).to eq([invitation.id])
    expect(ConversationInvitation.where(conversation_id: conversation.id).pluck(:invitation_id)).to eq([invitation.id])
    expect(Conversation.find(conversation.id).waiting_invitations).to be_empty
    expect(invitation_mails).to eq(0)
  ensure
    stop([accepting, resending], [accepting_pid, resending_pid], release)
  end
end
