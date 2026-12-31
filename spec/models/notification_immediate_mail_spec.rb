# frozen_string_literal: true

require 'rails_helper'

# What:  which mail row the fanout sends at once (Notification#should_send_immediately?), asked
#        for every event type, every priority and every action of a ticket.
# Why:   nobody comes back to a row that was left waiting. An event type that drops out of the
#        list ends its mails without an error, and one that slips in mails about everything.
# How:   rows that are built and never saved; the list is written out here on purpose, so a
#        change of the constant has to be made twice.
RSpec.describe Notification, '#should_send_immediately?' do
  before { ActsAsTenant.current_tenant = build(:organisation) }
  after { ActsAsTenant.current_tenant = nil }

  def row(event_type, priority: 'normal', type: 'Ticket', payload: {})
    described_class.new(event_type: event_type, priority: priority, notifiable_type: type, channel: 'email', payload: payload)
  end

  immediate = %w[mention ticket_assigned ticket_blocker ticket_commented ticket_status_changed]

  described_class.event_types.each_key do |event_type|
    sent = immediate.include?(event_type)

    it "#{sent ? 'sends' : 'leaves'} a row of the event #{event_type} with an ordinary priority" do
      expect(row(event_type).should_send_immediately?).to be(sent)
    end
  end

  { 'low' => false, 'normal' => false, 'high' => true, 'critical' => true }.each do |priority, sent|
    it "answers #{sent} for an event outside the list with the priority #{priority}" do
      expect(row('project_announcement', priority: priority, type: 'Project').should_send_immediately?).to be(sent)
    end
  end

  it 'knows every priority a row can have' do
    expect(described_class.priorities.keys).to match_array(%w[low normal high critical])
  end

  # Edits of a ticket that tell less than a comment. `updated` is the one that arrives as
  # `ticket_status_changed`, whatever was edited.
  %w[description_changed title_changed custom_attributes_changed updated subscriber_added subscriber_removed].each do |action|
    it "leaves the quiet edit #{action}, though its event type is in the list" do
      expect(row('ticket_status_changed', payload: { 'action' => action }).should_send_immediately?).to be(false)
    end

    it "sends the quiet edit #{action} once its priority is high" do
      expect(row('ticket_status_changed', priority: 'high', payload: { 'action' => action }).should_send_immediately?).to be(true)
    end
  end

  { 'status_changed' => 'ticket_status_changed', 'priority_changed' => 'ticket_blocker',
    'assigned' => 'ticket_assigned', 'post_added' => 'ticket_commented' }.each do |action, event_type|
    it "sends the edit #{action}, which is no quiet one" do
      expect(row(event_type, payload: { 'action' => action }).should_send_immediately?).to be(true)
    end
  end
end
