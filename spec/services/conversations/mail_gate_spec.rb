# frozen_string_literal: true

require 'rails_helper'

# What:  the one place that says whether a mail about a conversation may go to one
#        of its participants, apart from the read rule (Conversations::MailGate):
#        the person's answer on the settings page, the stop the mail machinery
#        writes after a bounce or an unsubscribe, and a mute of the conversation.
# Why:   five callers ask it (the mail about new messages when it is written and
#        when it leaves, the clock that starts it, the mail to somebody left alone
#        and the one about a proposed successor). It asks nothing of the
#        organisation: every organisation has conversations.
# How:   every answer a person can give, each reason to keep quiet by itself beside
#        a person who gave none, and the two entry points held to one another.
RSpec.describe Conversations::MailGate, :ci_guard, type: :service do
  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:conversation) { create(:conversation, organisation: organisation, title: 'Budget') }
  let(:reader) { create(:user) }

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def choose(user, answer) = user.notification_settings.store_conversation_mail!(answer)

  def stop(user)
    NotificationPreference.create!(user: user, organisation_id: nil, scope_type: nil, scope_id: nil,
                                   event_type: Notifications::Constants::EVENT_TYPE_CONVERSATION_POSTED,
                                   channel: 'email', enabled: false, frequency: 'never')
  end

  # Only somebody who takes part can mute a conversation.
  def mute(user)
    create(:membership, user: user, organisation: organisation)
    create(:conversation_participant, conversation: conversation, user: user)
    NotificationSubscription.create!(user: user, subscribable: conversation, mode: 'mute', organisation: organisation)
  end

  def open?(user, about: conversation) = described_class.open?(conversation: about, user: user)

  it 'is open for somebody who never answered, and shut for exactly one of the answers' do
    expect(open?(reader)).to be(true)

    answers = User::NotificationSettings::CONVERSATION_MAIL_CHOICES.index_with do |answer|
      choose(reader, answer)
      open?(reader)
    end

    expect(answers).to eq('never' => false, 'when_away' => true, 'always' => true)
  end

  it 'is shut after a stop, whatever the person answered' do
    choose(reader, 'always')
    expect(open?(reader)).to be(true)

    stop(reader)

    expect(open?(reader)).to be(false)
  end

  it 'is shut for the conversation the person muted, and for no other conversation or person' do
    other = create(:conversation, organisation: organisation, title: 'Sommerfest')
    mute(reader)

    expect(open?(reader)).to be(false)
    expect(open?(reader, about: other)).to be(true)
    expect(open?(create(:user))).to be(true)
  end

  # A mail is asked about again when it leaves, long after it was written: by then the
  # conversation may be deleted and the account gone.
  it 'is shut where the conversation or the person is gone' do
    expect(open?(reader, about: nil)).to be(false)
    expect(open?(nil)).to be(false)
  end

  describe '.wanting' do
    # Asked for every recipient of a message at once. Only that call is watched for a
    # read per person; the setup and the comparison go person by person.
    it 'picks those the gate is open for, in the order they came in' do
      everybody = Prosopite.pause do
        never, stopped, muted, undecided, always = Array.new(5) { create(:user) }
        choose(never, 'never')
        stop(stopped)
        mute(muted)
        choose(always, 'always')
        [always, muted, never, undecided, stopped]
      end

      wanting = described_class.wanting(conversation: conversation, users: everybody)

      expect(wanting).to eq(everybody.values_at(0, 3))
      expect(wanting).to eq(Prosopite.pause { everybody.select { |user| open?(user) } })
    end

    it 'is nobody among nobody' do
      expect(described_class.wanting(conversation: conversation, users: [])).to eq([])
    end
  end
end
