# frozen_string_literal: true

require 'rails_helper'

# What:  GET /api/v1/notifications with listed_elsewhere (API 1.18.0, capability
#        notifications.listed_elsewhere). `exclude` leaves out the rows about a
#        conversation, in every organisation (Inbox::ListedElsewhere), in the
#        rows, in total, in unread_total and in by_organisation alike. `include`, a blank value and no parameter answer
#        as before 1.18. Anything else is a 400.
# Why:   a client that lists conversations in a place of their own would show a
#        new message twice, once there and once in its notifications, and count
#        it twice. Leaving the rows out after loading them would count wrong: the
#        counters are the server's. And a client that does not send the parameter
#        must read what it read before.
RSpec.describe 'API V1 notifications listed_elsewhere', :ci_guard, type: :request do
  include_context 'with conversations over a token'

  let(:project) { in_org(north) { create(:project, organisation: north, name: 'Kiefernweg') } }
  let(:ticket) { in_org(north) { create(:ticket, project: project, organisation: north, creator: author, title: 'Zaun streichen') } }

  let!(:ticket_row) do
    in_org(north) do
      grant_project_access(reader, project, :tickets, 'read_only')
      create(:notification, recipient: reader, organisation: north, notifiable: ticket, project: project,
                            event_type: 'system_message', state: 'queued', created_at: 1.hour.ago)
    end
  end
  let!(:north_conversation) { start_conversation(north, title: 'Angebot Musterprojekt') }
  let!(:quiet_conversation) { start_conversation(quiet, title: 'Lieferung Stillbach') }

  # The reader's inbox row about a conversation (asked several times in an example).
  def row_about(conversation)
    Prosopite.pause do
      in_org(conversation.organisation) do
        Notification.find_by!(recipient: reader, notifiable_type: 'Conversation', notifiable_id: conversation.id)
      end
    end
  end

  def list(pat = token_for(read_only: true), **query)
    get '/api/v1/notifications', params: query, headers: bearer(pat)
  end

  def ids = data.pluck('id')
  def unread_of(organisation) = meta['by_organisation'].find { |entry| entry['id'] == organisation.id }&.fetch('unread')

  it 'lists and counts the rows about a conversation when the parameter is not sent' do
    list

    expect(response).to have_http_status(:ok)
    expect(ids).to contain_exactly(ticket_row.id, row_about(north_conversation).id, row_about(quiet_conversation).id)
    expect(meta).to include('total' => 3, 'unread_total' => 3)
    expect(unread_of(north)).to eq(2)
    expect(unread_of(quiet)).to eq(1)
  end

  it 'answers include and a blank value like no parameter' do
    list
    plain = response.parsed_body

    each_request(['include', 'INCLUDE', ' include ', '']) do |value|
      list(listed_elsewhere: value)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq(plain), "listed_elsewhere=#{value.inspect}"
    end
  end

  it 'leaves the rows about a conversation out, in the rows and in every counter' do
    list(listed_elsewhere: 'exclude')

    expect(response).to have_http_status(:ok)
    expect(ids).to eq([ticket_row.id])
    expect(meta).to include('total' => 1, 'unread_total' => 1)
    expect(unread_of(north)).to eq(1)
    expect(unread_of(quiet)).to eq(0)
  end

  # API 1.22: a bundle is made of the rows the request lets through.
  it 'leaves them out of a list of bundles as well, and bundles them without it' do
    list(listed_elsewhere: 'exclude', bundle: 'subject')

    expect(ids).to eq([ticket_row.id])
    expect(meta).to include('total' => 1, 'unread_total' => 1)

    list(bundle: 'subject')

    expect(ids).to contain_exactly(ticket_row.id, row_about(north_conversation).id, row_about(quiet_conversation).id)
    expect(data.pluck('bundle')).to all(include('total' => 1, 'unread' => 1))
    expect(meta).to include('total' => 3, 'unread_total' => 3)
  end

  # Nobody ever switched conversations on for this organisation (the world leaves
  # it as it was made): its row about a conversation has a place of its own all the
  # same, and exclude leaves it out.
  it 'leaves the row out in an organisation whose conversations were never switched on' do
    list(organisation_ids: [quiet.id])
    expect(ids).to eq([row_about(quiet_conversation).id])

    list(listed_elsewhere: 'exclude', organisation_ids: [quiet.id])

    expect(response).to have_http_status(:ok)
    expect(ids).to eq([])
    expect(meta).to include('total' => 0, 'unread_total' => 0)
  end

  it 'narrows together with the other filters, and the counters follow' do
    Prosopite.pause do
      in_org(north) { row_about(north_conversation).update!(state: 'read', read_at: Time.current) }

      list(listed_elsewhere: 'exclude', status: 'all', organisation_id: north.id)
      expect(ids).to eq([ticket_row.id])
      expect(meta).to include('total' => 1, 'unread_total' => 1)

      list(status: 'all', organisation_id: north.id)
      expect(ids).to contain_exactly(ticket_row.id, row_about(north_conversation).id)
      expect(meta).to include('total' => 2, 'unread_total' => 1)

      list(listed_elsewhere: 'exclude', status: 'all', organisation_ids: [north.id, quiet.id])
      expect(ids).to eq([ticket_row.id])
      expect(meta).to include('total' => 1, 'unread_total' => 1)
      expect(meta['by_organisation'].pluck('id')).to contain_exactly(north.id, quiet.id)
    end
  end

  it 'refuses any other value' do
    each_request(['only', 'true', 'exclude,include']) do |value|
      list(listed_elsewhere: value)
      expect(response).to have_http_status(:bad_request), "listed_elsewhere=#{value.inspect}: #{response.status}"
      expect(response.parsed_body).to include('error' => 'bad_request', 'code' => 'invalid_input')
      expect(response.parsed_body['message']).to include('listed_elsewhere')
    end
    Prosopite.pause do
      get '/api/v1/notifications?listed_elsewhere[]=exclude', headers: bearer(token_for)
      expect(response).to have_http_status(:bad_request)
      get '/api/v1/notifications?listed_elsewhere[a]=exclude', headers: bearer(token_for)
      expect(response).to have_http_status(:bad_request)
      # The counterpart: the value the endpoint knows is answered.
      list(listed_elsewhere: 'exclude')
      expect(response).to have_http_status(:ok)
    end
  end

  it 'changes nothing for the MCP inbox, which does not know the parameter' do
    page = Notifications::InboxQuery.call(user: reader, reach: token_for.reach, status: nil)

    expect(page.rows.map(&:id)).to contain_exactly(ticket_row.id, row_about(north_conversation).id, row_about(quiet_conversation).id)
    expect(page.unread_total).to eq(3)
  end
end
