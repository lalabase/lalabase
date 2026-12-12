# frozen_string_literal: true

require 'rails_helper'

# The order in which a row of NotificationPreference decides has ONE owner,
# NotificationPreference.deciding_row: the item, its project, the organisation,
# the person's row for every organisation, and the default when none is there.
# Three readers go by it, each with rows it found its own way:
#
#   .resolve_for                  one event for one person (the suppressor, the
#                                 index outcome, the fallback of the fanout)
#   FanoutService#resolve_preference_from_batch
#                                 the rows the fanout loaded for all recipients
#   .delivered_without_scope      the table of the settings, where no item is named
#
# Until 2026-12-12 each of the three wrote the order out for itself. This file
# asks all three the same questions.
RSpec.describe NotificationPreference, 'the order in which a row decides', type: :model do
  let(:organisation) { create(:organisation) }
  let(:other_organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) } }
  let(:document) { ActsAsTenant.with_tenant(organisation) { create(:document, project: project) } }
  let(:event_type) { 'document_added' }
  let(:channel) { 'email' }

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def row(**attributes)
    described_class.create!({ user: user, event_type: event_type, channel: channel, enabled: true,
                              frequency: 'immediate' }.merge(attributes))
  end

  # One row per level, written in the order the levels are named: an example
  # runs once with the row that decides written first and once with it written
  # last, so no reader passes by taking the oldest or the newest row.
  def rows_of(levels)
    writers = {
      global: -> { row },
      organisation: -> { row(organisation: organisation) },
      project: -> { row(scope_type: 'Project', scope_id: project.id) },
      item: -> { row(scope_type: 'Document', scope_id: document.id) }
    }
    levels.index_with { |level| writers.fetch(level).call }
  end

  def fanout_for(trackable)
    activity = instance_double(Activity, trackable: trackable, actor: user, key: 'document.created', action: 'created')
    Notifications::FanoutService.new(instance_double(OutboxEvent, activity: activity, organisation: organisation))
  end

  # The three readers, asked for the row that decides for the document. A reader
  # that found none answers a default: a new row, on, never saved.
  def answers(trackable: document)
    loaded = described_class.where(user: user, event_type: event_type).to_a
    {
      deciding_row: described_class.deciding_row(loaded.select { |one| one.channel == channel },
                                                 scope: trackable, organisation: organisation),
      resolve_for: described_class.resolve_for(user: user, event_type: event_type, channel: channel, scope: trackable),
      fanout: fanout_for(trackable).send(:resolve_preference_from_batch, { preferences: { user.id => loaded } },
                                         user.id, channel)
    }
  end

  # Written out here, not read from the code: the strongest level first.
  order = %i[item project organisation global]

  (0..order.size).flat_map { |count| order.combination(count).to_a }.each do |levels|
    winner = order.find { |level| levels.include?(level) }
    writings = levels.size > 1 ? { 'written first' => levels, 'written last' => levels.reverse } : { nil => levels }

    writings.each do |written, in_order|
      it "lets #{winner || 'the default'} decide among #{levels.presence&.join(', ') || 'no rows'}#{", #{written}" if written}" do
        rows = rows_of(in_order)
        found = answers

        if winner
          expect(found.transform_values(&:id)).to eq(deciding_row: rows.fetch(winner).id, resolve_for: rows.fetch(winner).id,
                                                     fanout: rows.fetch(winner).id)
        else
          expect(found[:deciding_row]).to be_nil
          expect(found.values_at(:resolve_for, :fanout).map { |one| [one.persisted?, one.should_deliver_now?] })
            .to eq([[false, true], [false, true]])
        end
      end
    end
  end

  it 'saves nothing when the default decides' do
    expect { answers }.not_to change(described_class, :count)
  end

  describe 'a row that is not in the way of the item' do
    it 'does not decide: another item, another project, another organisation' do
      other_project = ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) }
      other_document = ActsAsTenant.with_tenant(organisation) { create(:document, project: other_project) }
      row(scope_type: 'Document', scope_id: other_document.id, enabled: false)
      row(scope_type: 'Project', scope_id: other_project.id, enabled: false)
      row(organisation: other_organisation, enabled: false)
      global = row

      expect(answers.transform_values(&:id).values.uniq).to eq([global.id])
    end

    # A row of an item carries the organisation of that item as well.
    it 'does not take a row of another item for the row of the organisation it carries' do
      other_document = ActsAsTenant.with_tenant(organisation) { create(:document, project: project) }
      row(organisation: organisation, scope_type: 'Document', scope_id: other_document.id, enabled: false)
      global = row

      expect(answers.transform_values(&:id).values.uniq).to eq([global.id])
    end

    it 'does not take a row that names a kind without an id for a row without an item' do
      row(scope_type: 'Project', scope_id: nil, enabled: false)
      row(organisation: organisation, scope_type: 'Document', scope_id: nil, enabled: false)

      expect(answers[:deciding_row]).to be_nil
      expect(answers.values_at(:resolve_for, :fanout).map(&:persisted?)).to eq([false, false])
    end

    it 'does not take a row that names an id without a kind for a row without an item' do
      row(organisation: organisation, scope_type: nil, scope_id: document.id, enabled: false)
      row(scope_type: nil, scope_id: project.id, enabled: false)

      expect(answers[:deciding_row]).to be_nil
      expect(answers.values_at(:resolve_for, :fanout).map(&:persisted?)).to eq([false, false])
    end

    it 'does not decide by the id alone: a row of another kind that names the same id' do
      row(scope_type: 'Ticket', scope_id: document.id, enabled: false)
      row(scope_type: 'Document', scope_id: project.id, enabled: false)

      expect(answers[:deciding_row]).to be_nil
      expect(answers.values_at(:resolve_for, :fanout).map(&:persisted?)).to eq([false, false])
    end
  end

  describe 'what does not belong to the question' do
    # The fanout loads the rows of an event for every channel at once.
    it 'leaves a row of another channel out, however closely it names the item' do
      row(channel: 'in_app', scope_type: 'Document', scope_id: document.id, enabled: false)
      row(channel: 'in_app', organisation: organisation, enabled: false)
      global = row

      expect(answers.transform_values(&:id).values.uniq).to eq([global.id])
    end

    # A job runs under the tenant of its own organisation, or under none.
    it 'goes by the organisation of the item, whatever the organisation of the request is' do
      organisation_row = row(organisation: organisation)
      row(organisation: other_organisation, enabled: false)
      document

      ActsAsTenant.current_tenant = other_organisation
      expect(described_class.resolve_for(user: user, event_type: event_type, channel: channel, scope: document))
        .to eq(organisation_row)

      ActsAsTenant.current_tenant = nil
      expect(described_class.resolve_for(user: user, event_type: event_type, channel: channel, scope: document))
        .to eq(organisation_row)
    end
  end

  # Not every item stands in a project, and one that did can name a project
  # that is gone. A stand-in, because every model that notifies has a project.
  describe 'an item without a project' do
    let(:memo_class) { stub_const('Memo', Struct.new(:id, :project, :project_id, :organisation)) }

    it 'skips the level of the project: a row that names the kind Project without an id does not decide' do
      memo = memo_class.new(SecureRandom.uuid, nil, nil, organisation)
      row(scope_type: 'Project', scope_id: nil, enabled: false)
      organisation_row = row(organisation: organisation)

      expect(answers(trackable: memo).transform_values(&:id).values.uniq).to eq([organisation_row.id])
    end

    it 'skips the level when the project it names is gone, whatever row still names that id' do
      memo = memo_class.new(SecureRandom.uuid, nil, project.id, organisation)
      row(scope_type: 'Project', scope_id: project.id, enabled: false)
      organisation_row = row(organisation: organisation)

      expect(answers(trackable: memo).transform_values(&:id).values.uniq).to eq([organisation_row.id])
    end

    it 'is decided by its own row first' do
      memo = memo_class.new(SecureRandom.uuid, nil, nil, organisation)
      row(organisation: organisation, enabled: false)
      own = row(scope_type: 'Memo', scope_id: memo.id)

      expect(answers(trackable: memo).transform_values(&:id).values.uniq).to eq([own.id])
    end

    # An item that knows organisations and has none is asked, and its answer
    # stands: the organisation of the request is not put in its place.
    it 'takes no organisation of the request for an item that has none' do
      memo = memo_class.new(SecureRandom.uuid, nil, nil, nil)
      row(organisation: organisation, enabled: false)
      global = row

      expect(described_class.resolve_for(user: user, event_type: event_type, channel: channel, scope: memo))
        .to eq(global)
    end
  end

  # The unique index takes a NULL for distinct, so two rows without an item can
  # stand on one level: two saves in the same moment each insert one. Which of
  # them decides is one rule for every reader, the one written last, so the
  # settings show the row that delivers.
  describe 'two rows on one level' do
    def twins(*rows)
      stored = rows.map do |one|
        { user_id: user.id, organisation_id: organisation.id, event_type: event_type, channel: channel,
          scope_type: nil, scope_id: nil, frequency: one[:enabled] ? 'immediate' : 'never',
          created_at: 1.day.ago }.merge(one)
      end
      described_class.insert_all(stored, returning: %w[id]).rows.flatten
    end

    def shown
      described_class.delivered_without_scope(user: user, organisation: organisation, event_types: [event_type],
                                              channels: [channel]).dig(event_type, channel)
    end

    it 'lets the one written last decide for every reader, stored first' do
      newer, = twins({ enabled: false, updated_at: 1.minute.ago }, { enabled: true, updated_at: 1.hour.ago })

      expect(answers.transform_values(&:id).values.uniq).to eq([newer])
      expect(shown).to be(false)
    end

    it 'lets the one written last decide for every reader, stored last' do
      _, newer = twins({ enabled: true, updated_at: 1.hour.ago }, { enabled: false, updated_at: 1.minute.ago })

      expect(answers.transform_values(&:id).values.uniq).to eq([newer])
      expect(shown).to be(false)
    end

    # Two rows of one instant: still one answer for every reader, whichever of
    # them the database hands out first.
    { 'stored first' => :itself, 'stored last' => :reverse }.each do |stored, order|
      it "gives one answer for two rows of the same instant, the one that counts #{stored}" do
        at = 1.minute.ago
        high = 'ffffffff-ffff-4fff-bfff-ffffffffffff'
        low = '00000000-0000-4000-8000-000000000001'
        twins(*[high, low].public_send(order).map { |id| { id: id, enabled: id == high, updated_at: at } })

        expect(answers.transform_values(&:id).values.uniq).to eq([high])
        expect(shown).to be(true)
      end
    end

    # Two saves of one moment are milliseconds apart, not minutes: the later one
    # decides also inside one second, and also where its id is the smaller one.
    it 'tells two rows of one second apart' do
      at = 1.minute.ago.change(usec: 500_000)
      high = 'ffffffff-ffff-4fff-bfff-ffffffffffff'
      low = '00000000-0000-4000-8000-000000000001'
      twins({ id: high, enabled: true, updated_at: at }, { id: low, enabled: false, updated_at: at + 0.001 })

      expect(answers.transform_values(&:id).values.uniq).to eq([low])
      expect(shown).to be(false)
    end

    # The level of every organisation has twins as well (a bounce writes its row
    # there without asking for one): the same rule on every level.
    { 'stored first' => :itself, 'stored last' => :reverse }.each do |stored, order|
      it "lets the one written last decide among two rows for every organisation, #{stored}" do
        rows = [{ organisation_id: nil, enabled: false, updated_at: 1.minute.ago },
                { organisation_id: nil, enabled: true, updated_at: 1.hour.ago }].public_send(order)
        ids = twins(*rows)
        newer = ids[rows.index { |one| !one[:enabled] }]

        expect(answers.transform_values(&:id).values.uniq).to eq([newer])
        expect(shown).to be(false)
      end
    end

    it 'still lets a stronger level decide, however old its row is' do
      twins({ enabled: false, updated_at: 1.minute.ago }, { enabled: false, updated_at: 2.minutes.ago })
      item = row(scope_type: 'Document', scope_id: document.id, updated_at: 1.year.ago)

      expect(answers.transform_values(&:id).values.uniq).to eq([item.id])
    end
  end

  describe 'a project as the item' do
    it 'is decided by its own row, then the organisation' do
      organisation_row = row(organisation: organisation)
      expect(answers(trackable: project).transform_values(&:id).values.uniq).to eq([organisation_row.id])

      project_row = row(scope_type: 'Project', scope_id: project.id)
      expect(answers(trackable: project).transform_values(&:id).values.uniq).to eq([project_row.id])
    end
  end

  describe '.resolve_for without an item' do
    def resolved = described_class.resolve_for(user: user, event_type: event_type, channel: channel)

    it 'goes by the organisation of the request, then the row for every organisation' do
      global = row
      expect(resolved).to eq(global)

      organisation_row = row(organisation: organisation)
      expect(resolved).to eq(organisation_row)
    end

    it 'knows no organisation outside a request: the row for every organisation decides' do
      row(organisation: organisation, enabled: false)
      global = row

      ActsAsTenant.current_tenant = nil

      expect(resolved).to eq(global)
    end

    it 'never takes a row an item or a project has' do
      row(scope_type: 'Project', scope_id: project.id, enabled: false)
      row(scope_type: 'Document', scope_id: document.id, enabled: false)

      expect(resolved).not_to be_persisted
    end

    it 'reads the rows of this person, event and channel only' do
      row(user: create(:user), enabled: false)
      row(event_type: 'system_message', enabled: false)
      row(channel: 'in_app', enabled: false)

      expect(resolved).not_to be_persisted
    end

    it 'takes the channel as a word or as a symbol' do
      global = row

      expect(described_class.resolve_for(user: user, event_type: event_type, channel: :email)).to eq(global)
    end
  end

  describe '.delivered_without_scope, the table of the settings' do
    def table(event_types: %w[document_added system_message], channels: %w[in_app email])
      described_class.delivered_without_scope(user: user, organisation: organisation,
                                              event_types: event_types, channels: channels)
    end

    it 'is on for every event and channel nobody set' do
      expect(table).to eq('document_added' => { 'in_app' => true, 'email' => true },
                          'system_message' => { 'in_app' => true, 'email' => true })
    end

    it 'goes by the row of the organisation, else the row for every organisation' do
      row(organisation: organisation, enabled: false, frequency: 'never')
      row(event_type: 'system_message', enabled: false, frequency: 'never')
      row(event_type: 'system_message', channel: 'in_app', enabled: false, frequency: 'never')
      row(event_type: 'system_message', channel: 'in_app', organisation: organisation)

      expect(table).to eq('document_added' => { 'in_app' => true, 'email' => false },
                          'system_message' => { 'in_app' => true, 'email' => false })
    end

    it 'says what the delivery decides: every cell is .resolve_for without an item' do
      row(organisation: organisation, enabled: false)
      row(event_type: 'system_message', organisation: other_organisation, enabled: false)
      row(event_type: 'system_message', channel: 'in_app', enabled: true, frequency: 'never')

      # Asked cell by cell on purpose, which is what an N+1 looks like.
      expected = Prosopite.pause do
        %w[document_added system_message].index_with do |event|
          %w[in_app email].index_with do |one_channel|
            described_class.resolve_for(user: user, event_type: event, channel: one_channel).should_deliver_now?
          end
        end
      end

      expect(table).to eq(expected)
      expect(table).to eq('document_added' => { 'in_app' => true, 'email' => false },
                          'system_message' => { 'in_app' => false, 'email' => true })
    end

    it 'is off for a row that is on and never delivered' do
      row(organisation: organisation, enabled: true, frequency: 'never')

      expect(table.dig('document_added', 'email')).to be(false)
    end

    it 'leaves out what an item, a project, another organisation or another person set' do
      row(scope_type: 'Project', scope_id: project.id, enabled: false)
      row(scope_type: 'Document', scope_id: document.id, enabled: false)
      row(organisation: other_organisation, enabled: false)
      row(user: create(:user), organisation: organisation, enabled: false)

      expect(table.dig('document_added', 'email')).to be(true)
    end

    it 'answers the events and channels it was asked for, in their order' do
      answer = table(event_types: %w[system_message document_added], channels: %w[email])

      expect(answer.keys).to eq(%w[system_message document_added])
      expect(answer.values.map(&:keys)).to eq([%w[email], %w[email]])
    end

    it 'reads the rows once, however many boxes the table has' do
      row(organisation: organisation)
      user
      organisation
      statements = []
      counter = lambda do |_name, _start, _finish, _id, payload|
        statements << payload[:sql] if payload[:sql].include?('notification_preferences') && payload[:name] != 'SCHEMA'
      end

      ActiveSupport::Notifications.subscribed(counter, 'sql.active_record') do
        table(event_types: described_class.event_types.keys, channels: described_class.channels.keys)
      end

      expect(statements.size).to eq(1)
    end

    it 'saves nothing' do
      expect { table }.not_to change(described_class, :count)
    end
  end
end
