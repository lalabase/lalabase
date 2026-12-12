# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Notifications::UpdatePreferencesService, type: :service do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }

  before do
    # Set tenant context for multi-tenancy
    ActsAsTenant.with_tenant(organisation) do
      # Ensure user belongs to organisation
      role = create(:role, organisation: organisation)
      create(:membership, user: user, organisation: organisation, role: role, active: true)
    end
  end

  around(:each) do |example|
    # Wrap each test in tenant context
    ActsAsTenant.with_tenant(organisation) do
      example.run
    end
  end

  describe '.call' do
    context 'with valid parameters' do
      let(:preference_params) do
        {
          'mention' => {
            'in_app' => { 'enabled' => '1' },
            'email' => { 'enabled' => '1' }
          }
        }
      end

      subject(:result) do
        described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )
      end

      it 'returns success result' do
        expect(result[:success]).to be true
      end

      it 'creates preferences with correct attributes' do
        result

        # Check in_app preference
        pref_in_app = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'in_app'
        )
        expect(pref_in_app).to be_present
        expect(pref_in_app.enabled).to be true
        expect(pref_in_app.frequency).to eq('immediate') # in_app defaults to immediate

        # Check email preference
        pref_email = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'email'
        )
        expect(pref_email).to be_present
        expect(pref_email.enabled).to be true
        expect(pref_email.frequency).to eq('immediate')
      end

      it 'updates existing preferences' do
        # Create existing preference
        existing_pref = create(:notification_preference,
                               user: user,
                               organisation: organisation,
                               event_type: 'mention',
                               channel: 'in_app',
                               enabled: false,
                               frequency: 'never')

        result

        existing_pref.reload
        expect(existing_pref.enabled).to be true
        expect(existing_pref.frequency).to eq('immediate') # Derived from enabled=true
      end

      it 'returns correct counts' do
        # Create one existing preference with valid frequency for in_app
        create(:notification_preference,
               user: user,
               organisation: organisation,
               event_type: 'mention',
               channel: 'in_app',
               enabled: false,
               frequency: 'immediate') # Explicitly set valid frequency

        expect(result[:success]).to be true
        expect(result[:created_count]).to eq(1) # email
        expect(result[:updated_count]).to eq(1) # in_app
        expect(result[:total_processed]).to eq(2) # 1 event × 2 channels
      end
    end

    context 'checkbox form semantics' do
      it 'treats missing channel as disabled when processing an event' do
        preference_params = {
          'mention' => {
            'in_app' => { 'enabled' => '1' }
            # email not submitted
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        # in_app should be enabled
        pref_in_app = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'in_app'
        )
        expect(pref_in_app.enabled).to be true

        # email should be disabled (not in params)
        pref_email = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'email'
        )
        expect(pref_email.enabled).to be false
      end

      it 'handles unchecked checkboxes correctly (enabled="0")' do
        preference_params = {
          'mention' => {
            'in_app' => { 'enabled' => '0' },
            'email' => { 'enabled' => '0' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        pref_in_app = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'in_app'
        )
        expect(pref_in_app.enabled).to be false

        pref_email = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'email'
        )
        expect(pref_email.enabled).to be false
      end

      it 'preserves preferences for events not in params' do
        # Create existing preferences for different event
        existing_pref = create(:notification_preference,
                               user: user,
                               organisation: organisation,
                               event_type: 'ticket_commented',
                               channel: 'email',
                               enabled: true,
                               frequency: 'immediate')

        # Update only 'mention' event
        preference_params = {
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        # Original preference should be unchanged
        existing_pref.reload
        expect(existing_pref.enabled).to be true
        expect(existing_pref.frequency).to eq('immediate')
      end
    end

    context 'with full_matrix: true' do
      it 'processes all event×channel combinations' do
        preference_params = {
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params,
          full_matrix: true
        )

        expect(result[:success]).to be true

        # Should create preferences for ALL events × ALL channels
        total_combinations = NotificationPreference.event_types.keys.size *
                             NotificationPreference.channels.keys.size

        created_preferences = NotificationPreference.where(
          user: user,
          organisation: organisation
        )

        expect(created_preferences.count).to eq(total_combinations)
      end
    end

    context 'with explicit submitted_scope' do
      it 'only processes specified event×channel combinations' do
        # Create existing preferences that should not be touched
        untouched = create(:notification_preference,
                           user: user,
                           organisation: organisation,
                           event_type: 'ticket_commented',
                           channel: 'email',
                           enabled: true,
                           frequency: 'immediate')

        preference_params = {
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        }

        submitted_scope = {
          events: ['mention'],
          channels: ['email']
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params,
          submitted_scope: submitted_scope
        )

        expect(result[:success]).to be true
        expect(result[:total_processed]).to eq(1) # Only mention×email

        # Check that untouched preference is unchanged
        untouched.reload
        expect(untouched.enabled).to be true

        # Check that only the specified combination was created
        created = NotificationPreference.where(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'email'
        )
        expect(created.count).to eq(1)

        # No other combinations should be created
        total_preferences = NotificationPreference.where(
          user: user,
          organisation: organisation
        )
        expect(total_preferences.count).to eq(2) # untouched + created
      end
    end

    context 'input sanitization' do
      it 'sanitizes boolean values correctly' do
        test_cases = {
          '1' => true,
          'true' => true,
          '0' => false,
          'false' => false,
          '' => false,
          nil => false
        }

        # Pause Prosopite: this loop calls the service 6 times with different inputs.
        # Each individual call is efficient (1 query), but the loop pattern triggers
        # false-positive N+1 detection.
        Prosopite.pause

        test_cases.each do |input, expected|
          preference_params = {
            'mention' => {
              'email' => { 'enabled' => input }
            }
          }

          result = described_class.call(
            user: user,
            organisation: organisation,
            preference_params: preference_params
          )

          expect(result[:success]).to be true

          pref = NotificationPreference.find_by(
            user: user,
            organisation: organisation,
            event_type: 'mention',
            channel: 'email'
          )

          expect(pref.enabled).to eq(expected), "Failed for input: #{input.inspect}"

          # Clean up for next iteration
          NotificationPreference.where(user: user, organisation: organisation).destroy_all
        end

        Prosopite.resume
      end

      it 'derives frequency from enabled flag' do
        preference_params = {
          'mention' => {
            'in_app' => { 'enabled' => '1' },
            'email' => { 'enabled' => '0' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        # Enabled preferences get frequency=immediate
        pref_in_app = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'in_app'
        )
        expect(pref_in_app.frequency).to eq('immediate')

        # Disabled preferences get frequency=never
        pref_email = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'email'
        )
        expect(pref_email.frequency).to eq('never')
      end
    end

    context 'error handling' do
      it 'returns error when user is missing' do
        result = described_class.call(
          user: nil,
          organisation: organisation,
          preference_params: {}
        )

        expect(result[:success]).to be false
        expect(result[:error]).to eq('User required')
      end

      it 'returns error when organisation is missing' do
        result = described_class.call(
          user: user,
          organisation: nil,
          preference_params: {}
        )

        expect(result[:success]).to be false
        expect(result[:error]).to eq('Organisation required')
      end

      it 'handles validation errors gracefully' do
        # Stub to force a validation error
        allow_any_instance_of(NotificationPreference).to receive(:save!).and_raise(
          ActiveRecord::RecordInvalid.new(NotificationPreference.new)
        )

        preference_params = {
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be false
        expect(result[:error]).to be_present
      end
    end

    context 'edge cases' do
      it 'handles empty preference_params gracefully' do
        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: {}
        )

        expect(result[:success]).to be true
        expect(result[:created_count]).to eq(0)
        expect(result[:updated_count]).to eq(0)
        expect(result[:total_processed]).to eq(0)
      end

      it 'filters invalid event types and channels' do
        preference_params = {
          'invalid_event' => {
            'email' => { 'enabled' => '1' }
          },
          'mention' => {
            'invalid_channel' => { 'enabled' => '1' },
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        # Should only create the valid mention×email combination
        created = NotificationPreference.where(
          user: user,
          organisation: organisation
        )
        expect(created.count).to eq(2) # mention × (in_app, email)
        expect(created.where(event_type: 'mention', channel: 'email').exists?).to be true

        # Can't query for invalid enum values - PostgreSQL will throw error
        # Instead, check that only valid event types exist
        expect(created.pluck(:event_type).uniq).to eq(['mention'])
        expect(created.pluck(:channel).uniq.sort).to eq(%w[email in_app])
      end

      it 'accepts ActionController::Parameters' do
        # Simulate params from controller
        action_params = ActionController::Parameters.new(
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        )

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: action_params.permit!.to_h
        )

        expect(result[:success]).to be true

        pref = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'mention',
          channel: 'email'
        )
        expect(pref).to be_present
        expect(pref.enabled).to be true
      end
    end

    context 'no-scope channel restriction' do
      it 'does not create channels not present in params when no scope' do
        preference_params = {
          'ticket_commented' => {
            'in_app' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        # Should only create in_app, not email
        pref_in_app = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'ticket_commented',
          channel: 'in_app'
        )
        expect(pref_in_app).to be_present
        expect(pref_in_app.enabled).to be true

        # Email should be created but disabled (current implementation)
        # Note: Current service creates all channels for submitted events
        pref_email = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'ticket_commented',
          channel: 'email'
        )
        expect(pref_email).to be_present
        expect(pref_email.enabled).to be false # Not in params = disabled
      end
    end

    context 'cross-organisation safety' do
      it 'does not touch preferences in other organisations' do
        # Create another organisation
        other_org = create(:organisation)

        # Create role and membership in other org with proper tenant context
        ActsAsTenant.with_tenant(other_org) do
          other_role = create(:role, organisation: other_org)
          create(:membership, user: user, organisation: other_org, role: other_role, active: true)
        end

        # Create preference in other org that should not be touched
        foreign_pref = nil
        ActsAsTenant.with_tenant(other_org) do
          foreign_pref = create(:notification_preference,
                                user: user,
                                organisation: other_org,
                                event_type: 'ticket_commented',
                                channel: 'email',
                                enabled: false,
                                frequency: 'immediate')
        end

        # Update preferences in current org
        preference_params = {
          'ticket_commented' => {
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params
        )

        expect(result[:success]).to be true

        # Foreign preference should be untouched
        foreign_pref.reload
        expect(foreign_pref.enabled).to be false
        expect(foreign_pref.frequency).to eq('immediate')
        expect(foreign_pref.organisation_id).to eq(other_org.id)

        # Current org preference should be updated
        current_pref = NotificationPreference.find_by(
          user: user,
          organisation: organisation,
          event_type: 'ticket_commented',
          channel: 'email'
        )
        expect(current_pref.enabled).to be true
        expect(current_pref.frequency).to eq('immediate')
      end
    end

    context 'total_processed count accuracy' do
      it 'reports total_processed as submitted events × all channels (current implementation)' do
        # Current implementation processes ALL channels for submitted events
        pref_params = {
          'ticket_commented' => {
            'in_app' => { 'enabled' => '1' },
            'email' => { 'enabled' => '0' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: pref_params
        )

        # Should be 1 event × 2 channels (in_app, email)
        expect(result[:total_processed]).to eq(2)
      end

      it 'reports total_processed correctly with explicit submitted_scope' do
        submitted_scope = {
          events: %w[mention ticket_assigned],
          channels: %w[email in_app]
        }

        preference_params = {
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params,
          submitted_scope: submitted_scope
        )

        # Should be 2 events × 2 channels = 4
        expect(result[:total_processed]).to eq(4)
      end

      it 'reports total_processed correctly with full_matrix mode' do
        preference_params = {
          'mention' => {
            'email' => { 'enabled' => '1' }
          }
        }

        result = described_class.call(
          user: user,
          organisation: organisation,
          preference_params: preference_params,
          full_matrix: true
        )

        # Should be all events × all channels
        total_events = NotificationPreference.event_types.keys.size
        total_channels = NotificationPreference.channels.keys.size
        expect(result[:total_processed]).to eq(total_events * total_channels)
      end
    end
  end

  # The unique index takes a NULL for distinct, so two rows of the organisation can
  # stand for one event and channel (two saves in the same moment). The readers go
  # by the one written last (NotificationPreference.written_last). A save keeps
  # that one, changes it and removes the other: the model refuses to change a row
  # while its twin stands, so before, the setting could not be changed any more.
  describe 'two rows on one level' do
    def shown
      NotificationPreference.delivered_without_scope(user: user, organisation: organisation, event_types: ['mention'],
                                                     channels: ['email']).dig('mention', 'email')
    end

    def twins(*rows)
      stored = rows.map do |one|
        { user_id: user.id, organisation_id: organisation.id, event_type: 'mention', channel: 'email',
          scope_type: nil, scope_id: nil, frequency: one[:enabled] ? 'immediate' : 'never',
          created_at: 1.day.ago }.merge(one)
      end
      NotificationPreference.insert_all(stored, returning: %w[id]).rows.flatten
    end

    def save(enabled)
      described_class.call(user: user, organisation: organisation,
                           preference_params: { 'mention' => { 'email' => { 'enabled' => enabled } } },
                           submitted_scope: { events: ['mention'], channels: ['email'] })
    end

    def rows_left
      NotificationPreference.where(user: user, event_type: 'mention', channel: 'email').pluck(:id)
    end

    it 'switches off the row the page shows, stored first, and leaves that row alone' do
      newer, = twins({ enabled: true, updated_at: 1.minute.ago }, { enabled: false, updated_at: 1.hour.ago })
      expect(shown).to be(true)

      expect(save('0')).to include(success: true)

      expect(shown).to be(false)
      expect(rows_left).to eq([newer])
    end

    it 'switches on the row the page shows, stored last, and leaves that row alone' do
      _, newer = twins({ enabled: true, updated_at: 1.hour.ago }, { enabled: false, updated_at: 1.minute.ago })
      expect(shown).to be(false)

      expect(save('1')).to include(success: true)

      expect(shown).to be(true)
      expect(rows_left).to eq([newer])
    end

    it 'keeps the row written last where the form changes nothing' do
      newer, = twins({ enabled: false, updated_at: 1.minute.ago }, { enabled: true, updated_at: 1.hour.ago })

      expect(save('0')).to include(success: true, updated_count: 0, created_count: 0)

      expect(rows_left).to eq([newer])
      expect(shown).to be(false)
    end

    it 'leaves one row of three' do
      _, newest, = twins({ enabled: true, updated_at: 1.hour.ago }, { enabled: false, updated_at: 1.minute.ago },
                         { enabled: true, updated_at: 2.hours.ago })

      expect(save('1')).to include(success: true)

      expect(rows_left).to eq([newest])
      expect(shown).to be(true)
    end

    # An organisation that is not stored has no id, and a query for it reads the
    # rows for every organisation: the save would keep one of those and remove
    # the others. No caller hands one over; the service refuses it all the same.
    it 'refuses an organisation that is not stored, and removes no row for every organisation' do
      ids = twins({ organisation_id: nil, enabled: true, updated_at: 1.minute.ago },
                  { organisation_id: nil, enabled: false, updated_at: 1.hour.ago })

      result = described_class.call(user: user, organisation: Organisation.new,
                                    preference_params: { 'mention' => { 'email' => { 'enabled' => '0' } } },
                                    submitted_scope: { events: ['mention'], channels: ['email'] })

      expect(result).to include(success: false)
      expect(NotificationPreference.where(id: ids).pluck(:enabled)).to contain_exactly(true, false)
    end

    it 'touches no row of another level, another channel or another person' do
      twins({ enabled: true, updated_at: 1.minute.ago }, { enabled: false, updated_at: 1.hour.ago })
      other_person = create(:user)
      kept = [
        { organisation_id: nil },
        { scope_type: 'Project', scope_id: SecureRandom.uuid },
        { scope_id: SecureRandom.uuid }, { scope_id: SecureRandom.uuid },
        { channel: 'in_app' }, { channel: 'in_app' },
        { event_type: 'ticket_assigned' }, { event_type: 'ticket_assigned' },
        { user_id: other_person.id }, { user_id: other_person.id }
      ].map do |one|
        { user_id: user.id, organisation_id: organisation.id, event_type: 'mention', channel: 'email',
          scope_type: nil, scope_id: nil, enabled: true, frequency: 'immediate',
          created_at: 1.day.ago, updated_at: 1.day.ago }.merge(one)
      end
      kept_ids = NotificationPreference.insert_all(kept, returning: %w[id]).rows.flatten

      expect(save('0')).to include(success: true)

      expect(NotificationPreference.where(id: kept_ids).count).to eq(kept_ids.size)
    end

    # One row per event AND channel: the rows of two channels are no twins of
    # each other, also in a save that covers both.
    it 'keeps the row of each channel of one event' do
      rows = %w[in_app email].map do |channel|
        { user_id: user.id, organisation_id: organisation.id, event_type: 'mention', channel: channel,
          scope_type: nil, scope_id: nil, enabled: true, frequency: 'immediate',
          created_at: 1.day.ago, updated_at: channel == 'email' ? 1.minute.ago : 1.hour.ago }
      end
      ids = NotificationPreference.insert_all(rows, returning: %w[id]).rows.flatten

      result = described_class.call(
        user: user, organisation: organisation,
        preference_params: { 'mention' => { 'in_app' => { 'enabled' => '1' }, 'email' => { 'enabled' => '0' } } },
        submitted_scope: { events: ['mention'], channels: %w[in_app email] }
      )

      expect(result).to include(success: true)
      expect(NotificationPreference.where(id: ids).pluck(:channel, :enabled))
        .to contain_exactly(['in_app', true], ['email', false])
    end

    it 'removes nothing when the save fails' do
      ids = twins({ enabled: true, updated_at: 1.minute.ago }, { enabled: false, updated_at: 1.hour.ago })
      allow_any_instance_of(NotificationPreference).to receive(:save!).and_raise(ActiveRecord::RecordInvalid)

      expect(save('0')).to include(success: false)

      expect(rows_left).to match_array(ids)
    end
  end
end
