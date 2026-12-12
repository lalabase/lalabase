# frozen_string_literal: true

require 'rails_helper'

# What:  the one step every way into a conversation that exists takes
#        (Conversations::BeginParticipation): being added, being accepted as a
#        successor, accepting an invitation sent for the conversation.
# Why:   the three ways wrote the same four things, each for itself: the system
#        entry, the place of the conversation in the list, the participant row
#        with the read mark at the entry, the inbox row kept from an earlier
#        participation. A way in that forgot one of them would let somebody
#        start with old messages unread, or with a row that counts posts from
#        before.
# How:   called as its callers call it, under the tenant, and read as stored.
#        What each way decides before it (who may, whom, the lock of the
#        conversation row) is the spec of that way.
RSpec.describe Conversations::BeginParticipation, :ci_guard, type: :service do
  include ActiveSupport::Testing::TimeHelpers

  let(:organisation) { create(:organisation) }
  let(:role) { create(:role, organisation: organisation) }
  let(:creator) { member }
  let(:colleague) { member }
  let(:newcomer) { member }
  let(:conversation) { create(:conversation, creator: creator, title: 'Budget') }
  let(:start) { Time.zone.local(2026, 12, 12, 9, 0, 0) }

  before do
    ActsAsTenant.current_tenant = organisation
    travel_to(start)
    [creator, colleague].each { |user| create(:conversation_participant, conversation: conversation, user: user) }
  end

  after do
    travel_back
    ActsAsTenant.current_tenant = nil
  end

  def member
    user = create(:user)
    create(:membership, user: user, organisation: organisation, role: role, active: true)
    User.find(user.id)
  end

  def begin_participation(user: newcomer, at: start + 5.minutes, **options)
    travel_to(at)
    described_class.call(conversation: Conversation.find(conversation.id), user: user,
                         system_event: ConversationPost::SystemEvents::PARTICIPANT_ADDED,
                         author: creator, added_by_id: creator.id, **options)
  end

  def message(by:, at:)
    travel_to(at)
    Actors::PostToConversation.call(conversation: Conversation.find(conversation.id), params: { body: 'Hallo' },
                                    current_user: by).resource
  end

  def participant(user)
    ConversationParticipant.find_by(conversation_id: conversation.id, user_id: user.id)
  end

  it 'writes the entry and the participant row, the read mark at the entry' do
    message(by: creator, at: start + 1.minute)

    entry = begin_participation

    expect(entry).to eq(ConversationPost.where(conversation_id: conversation.id).in_order.last)
    expect(entry).to have_attributes(kind: 'system', system_event: 'participant_added', origin: 'web',
                                     organisation_id: organisation.id, user_id: creator.id,
                                     subject_user_id: newcomer.id, second_user_id: nil, invitation_id: nil)
    expect(participant(newcomer)).to have_attributes(organisation_id: organisation.id, added_by_id: creator.id,
                                                     last_read_position: entry.position, archived_at: nil)
    expect(Conversation.visible_to(newcomer)).to include(conversation)
  end

  it 'moves the conversation in the list to the entry' do
    begin_participation(at: start + 5.minutes)

    expect(Conversation.find(conversation.id).last_post_at).to eq(start + 5.minutes)
  end

  it 'names a second person and an invitation in the entry where the way in has them' do
    invitation = create(:invitation, organisation: organisation, email: 'guest@example.com', role: role)

    entry = begin_participation(second_user_id: colleague.id, invitation: invitation)

    expect(entry).to have_attributes(second_user_id: colleague.id, invitation_id: invitation.id)
  end

  it 'takes who added the person as it is handed, apart from who wrote the entry' do
    entry = described_class.call(conversation: Conversation.find(conversation.id), user: newcomer,
                                 system_event: ConversationPost::SystemEvents::INVITATION_ACCEPTED,
                                 author: newcomer, added_by_id: colleague.id)

    expect(entry).to have_attributes(system_event: 'invitation_accepted', user_id: newcomer.id,
                                     subject_user_id: newcomer.id)
    expect(participant(newcomer).added_by_id).to eq(colleague.id)
  end

  # A participation that ended with a message unread: the row stays stored (the
  # read rule hides it), the participant row is gone.
  it 'marks the inbox row kept from an earlier participation read' do
    create(:conversation_participant, conversation: conversation, user: newcomer)
    message(by: colleague, at: start + 30.seconds)
    ConversationParticipant.where(conversation_id: conversation.id, user_id: newcomer.id).delete_all
    row = Notification.find_by!(notifiable: conversation, recipient_id: newcomer.id)
    expect(row.read_at).to be_nil

    begin_participation

    expect(row.reload.read_at).to be_present
  end

  it 'writes nothing and answers nil for somebody who takes part already' do
    before_call = [ConversationPost.count, ConversationParticipant.count, Conversation.find(conversation.id).last_post_at]

    expect(begin_participation(user: colleague)).to be_nil

    expect([ConversationPost.count, ConversationParticipant.count, Conversation.find(conversation.id).last_post_at])
      .to eq(before_call)
  end

  it 'notifies nobody: the entry is no message' do
    expect { begin_participation }.not_to change(Notification, :count)
  end
end
