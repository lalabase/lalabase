# frozen_string_literal: true

require 'rails_helper'

# What a ticket update leaves in the activity trail (user report 05.09.2026).
#
# The description is ActionText: editing it changes no ticket column, only
# the rich_text row. Before the fix a description-only edit either left no
# trace at all (same editor - updater_id unchanged) or a raw
# "Updater: <uuid>" details row (different editor). Now the rich-text row
# itself is asked (Trackable#capture_rich_text_changes) and the ticket names
# the change like a title change: description_changed.
#
# A change stands in the history once, however often the ticket is written: the
# edit of a ticket with a new file stood there twice and was mailed twice, and of
# several fields changed in one go only the last one was told.
RSpec.describe 'Ticket update tracking' do
  let(:organisation) { create(:organisation) }
  let(:author) { create(:user, first_name: 'Guido', last_name: 'Boyke') }
  let(:editor) { create(:user, first_name: 'Erika', last_name: 'Musterfrau') }
  let(:project) { create(:project, organisation: organisation) }
  let(:ticket) { create(:ticket, project: project, organisation: organisation, content: 'Erste Fassung') }

  before do
    ActsAsTenant.current_tenant = organisation
    Current.user = author
    ticket
  end

  after do
    Current.user = nil
    ActsAsTenant.current_tenant = nil
  end

  it 'records a description edit as description_changed, not as a bare updated' do
    expect do
      ticket.update!(content: 'Zweite Fassung')
    end.to change { ticket.activities.where(action: 'description_changed').count }.by(1)

    expect(ticket.activities.where(action: 'updated')).to be_empty
  end

  it 'says what was updated in the timeline message' do
    ticket.update!(content: 'Zweite Fassung')
    activity = ticket.activities.find_by(action: 'description_changed')

    expect(activity.detailed_message).to include('Beschreibung geändert')
    # No details table: a body has no old/new pair worth showing.
    expect(activity.has_changes?).to be(false)
  end

  it 'records a description edit by ANOTHER person without updater noise' do
    Current.user = editor

    expect do
      ticket.update!(content: 'Dritte Fassung', updater: editor)
    end.to change { ticket.activities.where(action: 'description_changed').count }.by(1)

    activity = ticket.activities.where(action: 'description_changed').order(:created_at).last
    expect(activity.actor).to eq(editor)
    # The updater churn is bookkeeping and never becomes an activity of its own.
    expect(ticket.activities.where(action: 'updated')).to be_empty
  end

  it 'records NO activity when only the updater bookkeeping changed' do
    expect do
      ticket.update!(updater: editor)
    end.not_to(change { ticket.activities.count })
  end

  it 'keeps title and description changes as two named activities' do
    expect do
      ticket.update!(title: 'Neuer Titel', content: 'Vierte Fassung')
    end.to change { ticket.activities.where(action: 'title_changed').count }.by(1)
       .and change { ticket.activities.where(action: 'description_changed').count }.by(1)

    expect(ticket.activities.where(action: 'updated')).to be_empty
  end

  # A transaction tells what it did to the ticket when it commits. At that moment Rails knows the
  # changes of the LAST save only, and it keeps them on the object: whatever is added to the ticket
  # afterwards touches it, and that commit finds the same changes again.
  describe 'a ticket that is written more than once' do
    let(:ticket) do
      create(:ticket, project: project, organisation: organisation, title: 'Regal wackelt', content: 'Erste Fassung',
                      custom_attributes: { 'status' => 'open', 'priority' => 'low' })
    end

    # What the block leaves in the history: [action, old and new values], in its order.
    def told
      known = ticket.activities.pluck(:id)
      yield
      ticket.activities.where.not(id: known).order(:created_at).pluck(:action, :attribute_changes)
    end

    def set(values)
      ticket.update!(custom_attributes: ticket.custom_attributes.merge(values))
    end

    def undo = raise(ActiveRecord::Rollback)

    # What a form or a client adds to a ticket it has just saved, on the same object.
    additions = {
      'a file' => ->(target) { create(:ticket_document, ticket: target, organisation: target.organisation) },
      'a comment' => ->(target) { create(:post, ticket: target, organisation: target.organisation, user: target.creator) },
      'a time booking' => lambda { |target|
        create(:time_session, ticket: target, project: target.project, organisation: target.organisation, creator: target.creator)
      }
    }

    additions.each do |name, add|
      it "tells an edit once when #{name} is added after it" do
        expect(told do
          ticket.update!(title: 'Regal steht', content: 'Zweite Fassung')
          instance_exec(ticket, &add)
        end).to contain_exactly(['title_changed', { 'title' => ['Regal wackelt', 'Regal steht'] }], ['description_changed', {}])
      end

      it "tells a new ticket as created, and nothing else when #{name} is added after it" do
        instance_exec(ticket, &add)

        expect(ticket.activities.pluck(:action)).to eq(['created'])
      end
    end

    it 'tells a ticket that is created and edited in one transaction as created' do
      created = Ticket.transaction do
        create(:ticket, project: project, organisation: organisation).tap { |fresh| fresh.update!(title: 'Regal steht') }
      end
      created.touch

      expect(created.activities.pluck(:action)).to eq(['created'])
    end

    it 'tells every field of several saves once, from its first to its last value' do
      expect(told do
        Ticket.transaction do
          ticket.update!(title: 'Regal kippt', summary: 'Es kippt.')
          set('status' => 'wip')
          set('priority' => 'high')
          ticket.update!(title: 'Regal steht')
        end
      end).to contain_exactly(['title_changed', { 'title' => ['Regal wackelt', 'Regal steht'] }],
                              ['status_changed', { 'status' => %w[open wip] }],
                              ['priority_changed', { 'priority' => %w[low high] }],
                              ['updated', { 'summary' => [nil, 'Es kippt.'] }])
    end

    it 'tells a changed description when another field is saved after it' do
      expect(told do
        Ticket.transaction do
          ticket.update!(content: 'Zweite Fassung')
          set('status' => 'wip')
        end
      end.map(&:first)).to contain_exactly('description_changed', 'status_changed')
    end

    it 'tells a description once that was written twice in one transaction' do
      expect(told do
        Ticket.transaction do
          ticket.update!(content: 'Zweite Fassung')
          ticket.update!(content: 'Dritte Fassung')
        end
      end).to eq([['description_changed', {}]])
    end

    it 'tells a change when the ticket is touched after it' do
      expect(told do
        Ticket.transaction do
          set('status' => 'wip')
          ticket.touch
        end
      end).to eq([['status_changed', { 'status' => %w[open wip] }]])
    end

    it 'tells nothing about a value that is what it was once the transaction ends' do
      expect(told do
        Ticket.transaction do
          ticket.update!(title: 'Regal steht')
          set('status' => 'wip', 'priority' => 'high')
          set('status' => 'open')
          ticket.update!(title: 'Regal wackelt')
        end
      end).to eq([['priority_changed', { 'priority' => %w[low high] }]])
    end

    # The object lives on after a rollback, and its next commit is another one's.
    it 'tells nothing of what was rolled back, not at the next commit either' do
      expect(told do
        Ticket.transaction do
          ticket.update!(title: 'Regal steht', content: 'Zweite Fassung')
          undo
        end
        ticket.reload
        set('status' => 'wip')
      end).to eq([['status_changed', { 'status' => %w[open wip] }]])
    end

    # An edit without a person (a job) has no entry. Kept for later, it would stand in the history
    # under the name of whoever writes next.
    it 'never tells an edit made for nobody as the edit of the next person' do
      expect(told do
        Current.set(user: nil) { ticket.update!(title: 'Regal steht') }
        set('status' => 'wip')
      end).to eq([['status_changed', { 'status' => %w[open wip] }]])
    end

    it 'tells nothing of an edit made while the tracking was off, not once it is on again either' do
      expect(told do
        ticket.define_singleton_method(:track_activities?) { false }
        ticket.update!(title: 'Regal steht', content: 'Zweite Fassung')
        ticket.define_singleton_method(:track_activities?) { true }
        set('status' => 'wip')
      end).to eq([['status_changed', { 'status' => %w[open wip] }]])
    end

    it 'tells what a transaction kept when a part of it was rolled back' do
      expect(told do
        Ticket.transaction do
          ticket.update!(title: 'Regal steht')
          Ticket.transaction(requires_new: true) do
            set('status' => 'wip')
            ticket.update!(title: 'Regal wackelt')
            ticket.update!(title: 'Regal steht') # the change that stays, made once more
            undo
          end
        end
      end).to eq([['title_changed', { 'title' => ['Regal wackelt', 'Regal steht'] }]])
    end
  end
end
