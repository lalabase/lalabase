# frozen_string_literal: true

require 'rails_helper'

# What:  opening a notification row about a conversation through its own address
#        (NotificationsController#open, the "open the full view" link of the inbox lane,
#        the cockpit and every deep link) leaves the row unread.
# Type:  Request spec.
# Why:   a conversation row is read only as far as its reader was shown, and only
#        Actors::MarkConversationRead knows what was shown. The address of a row shows
#        no message, so it must not read the row: it leads to the conversation, whose
#        page says what it showed (spec/requests/organisations/conversations_spec.rb,
#        "from the inbox"). Rows about other things still read as before.
RSpec.describe 'Opening a conversation row', :ci_guard, type: :request do
  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:reader) { create(:user) }
  let(:author) { create(:user) }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    role = create(:admin_role, organisation: organisation)
    [reader, author].each { |user| create(:membership, user: user, organisation: organisation, role: role) }
    sign_in reader
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  it 'leaves the row unread and leads to the conversation' do
    row, conversation = conversation_notification_row(organisation: organisation, recipient: reader, author: author)
    expect(row.notifiable).to eq(conversation)
    expect(row.reload.state).to eq('queued')

    get open_organisation_notification_path(organisation, row)

    expect(response).to have_http_status(:see_other)
    expect(response.location).to eq("http://www.example.com#{organisation_conversations_path(organisation, conversation: conversation.id)}")
    expect(row.reload.state).to eq('queued')
    expect(row.read_at).to be_nil
  end

  # The show action of a single row, which a mail names when it cannot build the open
  # address. The row of a conversation is not read on the way.
  it 'leaves the row unread on the show address too' do
    row, conversation = conversation_notification_row(organisation: organisation, recipient: reader, author: author)
    expect(row.notifiable).to eq(conversation)
    expect(row.reload.state).to eq('queued')

    get organisation_notification_path(organisation, row)

    expect(response).to have_http_status(:see_other)
    expect(row.reload.state).to eq('queued')
  end

  # A row about anything else is read by both of its addresses, and both lead to its subject.
  { 'open' => :open_organisation_notification_path, 'show' => :organisation_notification_path }.each do |name, address|
    it "still reads a row about a project on the #{name} address, and leads to the project" do
      project = create(:project, organisation: organisation)
      other = create(:notification, recipient: reader, organisation: organisation, notifiable: project, project: project,
                                    event_type: 'project_announcement', channel: 'in_app', state: 'queued')
      expect(other.reload.state).to eq('queued')

      get public_send(address, organisation, other)

      expect(response).to have_http_status(:see_other)
      expect(response.location).to eq("http://www.example.com#{organisation_project_path(organisation, project)}?from_notification=true")
      expect(other.reload.state).to eq('read')
    end
  end
end
