# frozen_string_literal: true

require 'rails_helper'
require 'support/email_log_test_helper'

RSpec.describe EmailLog, type: :model do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user, organisation: organisation) }
  let(:notification) do
    ActsAsTenant.with_tenant(organisation) do
      create(:notification,
             recipient: user,
             organisation: organisation,
             event_type: 'ticket_assigned',
             channel: 'email')
    end
  end
  let(:email_log) do
    ActsAsTenant.with_tenant(organisation) do
      create(:email_log,
             notification: notification,
             organisation: organisation,
             status: 'bounced',
             provider_message_id: SecureRandom.uuid)
    end
  end

  describe '#disable_all_email_notifications!' do
    it 'creates a disabled preference for every valid event type' do
      with_tenant(organisation) do
        expect do
          email_log.disable_all_email_notifications!
        end.to change(NotificationPreference, :count).by(Notifications::Constants::VALID_EVENT_TYPES.size)

        # Pause Prosopite for assertion loop — verification queries are not N+1
        Prosopite.pause
        Notifications::Constants::VALID_EVENT_TYPES.each do |event_type|
          pref = NotificationPreference.find_by(
            user: user,
            organisation_id: nil,
            scope_type: nil,
            scope_id: nil,
            event_type: event_type,
            channel: 'email'
          )
          expect(pref).to be_present, "Expected preference for #{event_type}"
          expect(pref.enabled).to be false
          expect(pref.frequency).to eq('never')
        end
        Prosopite.resume
      end
    end

    it 'is idempotent — second call creates no duplicates' do
      with_tenant(organisation) do
        email_log.disable_all_email_notifications!

        expect do
          email_log.disable_all_email_notifications!
        end.not_to change(NotificationPreference, :count)

        # Pause Prosopite for assertion loop — verification queries are not N+1
        Prosopite.pause
        Notifications::Constants::VALID_EVENT_TYPES.each do |event_type|
          pref = NotificationPreference.find_by(
            user: user,
            event_type: event_type,
            channel: 'email',
            organisation_id: nil
          )
          expect(pref.enabled).to be false
        end
        Prosopite.resume
      end
    end

    it 'creates global preferences without organisation_id' do
      with_tenant(organisation) do
        email_log.disable_all_email_notifications!

        prefs = NotificationPreference.where(user: user, channel: 'email')
        prefs.each do |pref|
          expect(pref.organisation_id).to be_nil
          expect(pref.scope_type).to be_nil
          expect(pref.scope_id).to be_nil
        end
      end
    end
  end

  # A row of an organisation is stronger than the one for every organisation
  # (NotificationPreference.deciding_row), and a save of the settings stores every box of its
  # section, the untouched ones as on. The address is the same in every organisation.
  describe 'a person who saved their settings before' do
    let(:elsewhere) { create(:organisation) }

    def saved(organisation, event_type, channel: 'email')
      create(:notification_preference, user: user, organisation: organisation, event_type: event_type, channel: channel,
                                       enabled: true, frequency: 'immediate')
    end

    def delivered(organisation)
      NotificationPreference.delivered_without_scope(user: user, organisation: organisation, channels: %w[in_app email],
                                                     event_types: %w[ticket_assigned ticket_commented])
    end

    before do
      Prosopite.pause
      [organisation, elsewhere].product(%w[ticket_assigned ticket_commented]).each { |org, event| saved(org, event) }
      saved(organisation, 'ticket_assigned', channel: 'in_app')
    end

    it 'gets no mail in any organisation after the stop for every event, and the list goes on' do
      with_tenant(organisation) { email_log.disable_all_email_notifications! }

      off = { 'in_app' => true, 'email' => false }
      expect([delivered(organisation), delivered(elsewhere)])
        .to all(eq('ticket_assigned' => off, 'ticket_commented' => off))
    end

    it 'gets no mail of that one kind in any organisation after the stop for one event' do
      with_tenant(organisation) { email_log.disable_single_event_email_notification! }

      expect([delivered(organisation), delivered(elsewhere)])
        .to all(eq('ticket_assigned' => { 'in_app' => true, 'email' => false },
                   'ticket_commented' => { 'in_app' => true, 'email' => true }))
    end

    # The rows of the two organisations say nothing about a third one.
    it 'gets no mail in an organisation they join later either' do
      with_tenant(organisation) { email_log.disable_single_event_email_notification! }
      expect(delivered(create(:organisation)))
        .to eq('ticket_assigned' => { 'in_app' => true, 'email' => false },
               'ticket_commented' => { 'in_app' => true, 'email' => true })

      with_tenant(organisation) { email_log.disable_all_email_notifications! }
      expect(delivered(create(:organisation)).values.pluck('email')).to eq([false, false])
    end

    it 'gets no mail about a project they once chose by itself' do
      project = create(:project, organisation: organisation)
      chosen = NotificationPreference.create!(user: user, organisation: organisation, scope_type: 'Project', scope_id: project.id,
                                              event_type: 'ticket_assigned', channel: 'email', enabled: true, frequency: 'immediate')

      with_tenant(organisation) { email_log.disable_all_email_notifications! }

      expect(chosen.reload).to have_attributes(enabled: false, frequency: 'never')
    end

    it 'leaves the rows of everybody else as they are' do
      other = create(:notification_preference, user: create(:user), organisation: organisation, event_type: 'ticket_assigned',
                                               channel: 'email', enabled: true, frequency: 'immediate')

      with_tenant(organisation) do
        email_log.disable_all_email_notifications!
        email_log.disable_single_event_email_notification!
      end

      expect(other.reload).to have_attributes(enabled: true, frequency: 'immediate')
    end

    it 'gets the mail again where they turn it on after the stop' do
      with_tenant(organisation) { email_log.disable_all_email_notifications! }
      Notifications::UpdatePreferencesService.call(
        user: user, organisation: organisation, preference_params: { 'ticket_assigned' => { 'email' => { 'enabled' => '1' } } },
        submitted_scope: { events: ['ticket_assigned'], channels: ['email'] }
      )

      expect(delivered(organisation).dig('ticket_assigned', 'email')).to be(true)
      expect(delivered(elsewhere).dig('ticket_assigned', 'email')).to be(false)
    end
  end

  describe '#disable_single_event_email_notification!' do
    it 'creates only one preference record for the notification event type' do
      with_tenant(organisation) do
        expect do
          email_log.disable_single_event_email_notification!
        end.to change(NotificationPreference, :count).by(1)

        pref = NotificationPreference.find_by(
          user: user,
          event_type: 'ticket_assigned',
          channel: 'email',
          organisation_id: nil
        )
        expect(pref).to be_present
        expect(pref.enabled).to be false
        expect(pref.frequency).to eq('never')
      end
    end

    it 'does not affect other event types' do
      with_tenant(organisation) do
        email_log.disable_single_event_email_notification!

        other_types = Notifications::Constants::VALID_EVENT_TYPES - ['ticket_assigned']
        other_prefs = NotificationPreference.where(
          user: user,
          event_type: other_types,
          channel: 'email',
          organisation_id: nil
        )
        expect(other_prefs).to be_empty
      end
    end
  end

  describe 'integration: record_bounce! with Permanent bounce' do
    it 'disables all 9 event types' do
      with_tenant(organisation) do
        EmailLog.record_bounce!(
          email_log.provider_message_id,
          { type: 'Permanent', reason: 'Mailbox not found', diagnostic_code: '550' }
        )

        Prosopite.pause
        Notifications::Constants::VALID_EVENT_TYPES.each do |event_type|
          pref = NotificationPreference.find_by(
            user: user,
            event_type: event_type,
            channel: 'email',
            organisation_id: nil
          )
          expect(pref).to be_present, "Expected disabled preference for #{event_type}"
          expect(pref.enabled).to be false
        end
        Prosopite.resume
      end
    end

    it 'does not disable for Temporary bounces' do
      with_tenant(organisation) do
        EmailLog.record_bounce!(
          email_log.provider_message_id,
          { type: 'Temporary', reason: 'Mailbox full', diagnostic_code: '452' }
        )

        prefs = NotificationPreference.where(user: user, channel: 'email', enabled: false)
        expect(prefs.count).to eq(0)
      end
    end
  end

  describe 'integration: record_complaint!' do
    it 'disables all 9 event types' do
      with_tenant(organisation) do
        EmailLog.record_complaint!(
          email_log.provider_message_id,
          { type: 'spam', user_agent: 'TestAgent' }
        )

        disabled_count = NotificationPreference.where(
          user: user,
          channel: 'email',
          enabled: false,
          organisation_id: nil
        ).count

        expect(disabled_count).to eq(Notifications::Constants::VALID_EVENT_TYPES.size)
      end
    end
  end

  # An invitation or an account mail has no notification, so nobody whose rows a stop could write.
  it 'switches nothing off for a mail that belongs to no notification' do
    without_tenant do
      log = EmailLog.create!(source: 'Devise::Mailer#confirmation_instructions', status: :sent, provider_message_id: 'account-mail')

      EmailLog.record_complaint!('account-mail', { type: 'spam' })
      log.disable_single_event_email_notification!

      expect(log.reload).to be_status_complaint
      expect(NotificationPreference.count).to eq(0)
    end
  end

  # What the provider says about the address counts, a mail this instance failed to send does
  # not: until 2026-12-31 the mail about a changed priority failed at each of its three attempts,
  # and one full mailbox beside them stopped every mail of the person.
  describe 'the stop after several bounces within 30 days' do
    # A mail to the person that ended this way.
    def mail(status, **attributes)
      about = create(:notification, recipient: user, organisation: organisation, event_type: 'ticket_commented', channel: 'email')
      create(:email_log, notification: about, organisation: organisation, status: status, provider_message_id: SecureRandom.uuid,
                         **attributes)
    end

    def bounce(type: 'Temporary')
      EmailLog.record_bounce!(mail('sent').provider_message_id, { type: type, reason: 'Mailbox full', diagnostic_code: '452' })
    end

    def stopped = NotificationPreference.where(user: user, channel: 'email', enabled: false, organisation_id: nil).count

    before do
      Prosopite.pause
      ActsAsTenant.current_tenant = organisation
    end

    it 'comes with the third one, also when each was temporary' do
      2.times { bounce }
      expect(stopped).to eq(0)

      bounce

      expect(stopped).to eq(Notifications::Constants::VALID_EVENT_TYPES.size)
    end

    it 'does not count a mail that failed here' do
      5.times { mail('failed') }

      bounce

      expect(stopped).to eq(0)
    end

    # Twice, because the first stop writes the rows and the second one finds them there.
    it 'counts from nothing again for somebody who turned a mail on after a stop, each time' do
      3.times { bounce }
      again = NotificationPreference.create!(user: user, organisation: organisation, event_type: 'ticket_commented',
                                             channel: 'email', enabled: true, frequency: 'immediate')

      2.times do
        2.times { bounce }
        expect(again.reload).to be_enabled

        bounce
        expect(again.reload).not_to be_enabled

        again.update!(enabled: true, frequency: 'immediate')
      end
    end

    # An unsubscribe at the provider ends one kind of mail. The others go on, and so does the count.
    it 'counts on past an unsubscribe from one kind of mail' do
      2.times { bounce }
      email_log.disable_single_event_email_notification!
      expect(stopped).to eq(1)

      bounce

      expect(stopped).to eq(Notifications::Constants::VALID_EVENT_TYPES.size)
    end

    it 'counts a bounce that is not yet 30 days old' do
      2.times { mail('bounced', created_at: 29.days.ago) }

      bounce

      expect(stopped).to eq(Notifications::Constants::VALID_EVENT_TYPES.size)
    end

    it 'does not count a bounce that is older or of somebody else' do
      2.times { mail('bounced', created_at: 31.days.ago) }
      others = create(:notification, recipient: create(:user), organisation: organisation, channel: 'email')
      2.times { create(:email_log, notification: others, organisation: organisation, status: 'bounced') }

      bounce

      expect(stopped).to eq(0)
    end
  end
end
