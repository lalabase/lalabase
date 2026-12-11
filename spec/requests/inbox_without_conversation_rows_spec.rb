# frozen_string_literal: true

require 'rails_helper'

# What:  the two lists of the notifications (the inbox of an organisation and the
#        inbox above the organisations), the numbers at "Ungelesen" and the
#        actions on "everything", for a reader who also has a row about a
#        conversation.
# Why:   a conversation has a place of its own ("Nachrichten") with a count of its
#        own, in every organisation. Its row stood among the notifications as
#        well: the same message in two places, counted twice, and "mark all as
#        read" read a message nobody had been shown.
# How:   one reader with an unread row about a ticket and an unread row about a
#        conversation, in two organisations; `sued` never had conversations
#        switched on, and leaves the row out all the same. Every claim that a row
#        is gone stands beside a row that is there.
RSpec.describe 'The inbox lists without the rows of conversations', :ci_guard, :real_transactions, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:nord) { create(:organisation, :conversations_enabled, name: 'Nord GmbH') }
  let(:sued) { create(:organisation, name: 'Sued GmbH') }
  let(:reader) { create(:user) }
  let(:author) { create(:user, first_name: 'Wilhelmine', last_name: 'Zeisig') }
  let(:stream_headers) { { 'Accept' => 'text/vnd.turbo-stream.html' } }
  let(:json_headers) { { 'Accept' => 'application/json' } }
  let(:event_title) { I18n.t('views.organisations.notifications.event_short.conversation_posted') }
  let(:every_state) { Inbox::MasterListPresenter::STATUS_VIEWS.fetch('all') }

  # The period headings are the reader's days (Berlin), and the factory writes a row
  # an hour ago: in the first hour after a Berlin midnight that row is yesterday's,
  # and the headings here read "yesterday" where they expect "today" (the guards job
  # was red that way on 2026-12-07 at 00:05). Noon in Berlin, a Wednesday.
  around { |example| travel_to(Time.utc(2026, 12, 9, 11)) { example.run } }

  before do
    sign_in reader
    Prosopite.pause # the layout and the inbox repeat reads that are not this spec's
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
  end

  def in_org(org, &) = ActsAsTenant.with_tenant(org, &)

  def join(org)
    in_org(org) do
      create(:membership, user: reader, organisation: org, role: create(:admin_role, organisation: org), active: true)
      create(:project, organisation: org, name: "Lager #{org.name}")
    end
  end

  # One unread row about a ticket (today) and one unread row about a conversation
  # (weeks ago, so it would stand under a period heading of its own).
  def mix_in(org, tickets: 1, conversation_at: 40.days.ago)
    project = join(org)
    ticket_rows = unread_ticket_rows(recipient: reader, project: project, count: tickets)
    conversation_row, conversation = conversation_notification_row(
      organisation: org, recipient: reader, author: author, title: 'Budget-Giraffe', at: conversation_at
    )
    { project: project, tickets: ticket_rows, ticket: ticket_rows.first,
      conversation_row: conversation_row, conversation: conversation }
  end

  def html(response_body) = Nokogiri::HTML5(response_body)

  def inbox_of(org, **params)
    get organisation_notifications_path(org, state_filters: every_state, **params)
    expect(response).to have_http_status(:ok)
    html(response.body)
  end

  def inbox_above(**params)
    get all_inboxes_path(state_filters: every_state, **params)
    expect(response).to have_http_status(:ok)
    html(response.body)
  end

  def listed_ids(doc) = doc.css('.inbox-row').pluck('data-notification-id')
  def checkbox_ids(doc) = doc.css('.inbox-row__check').pluck('data-notification-id')
  def headings(doc) = doc.css('h2.inbox-period').pluck('data-date-header')
  def pill(doc) = doc.at_css('#inbox_unread_count').text.strip

  def stream_pill(body)
    html(body).at_css('turbo-stream[target="inbox_unread_count"] template').inner_html
              .then { |markup| Nokogiri::HTML5.fragment(markup).at_css('#inbox_unread_count').text.strip }
  end

  def state_of(row) = ActsAsTenant.without_tenant { Notification.find(row.id).state }

  describe 'the inbox of an organisation' do
    %w[grouped chronological].each do |view_mode|
      it "lists the ticket and no row about the conversation (#{view_mode})" do
        mix = mix_in(nord)

        doc = inbox_of(nord, view_mode: view_mode)

        aggregate_failures do
          expect(listed_ids(doc)).to eq([mix[:ticket].id])
          expect(checkbox_ids(doc)).to eq([mix[:ticket].id])
          expect(response.body).not_to include(mix[:conversation_row].id)
          expect(response.body).not_to include('Budget-Giraffe')
        end
      end

      it "lists the ticket and no row about the conversation in an organisation that never had conversations switched on (#{view_mode})" do
        mix = mix_in(sued)

        doc = inbox_of(sued, view_mode: view_mode)

        aggregate_failures do
          expect(listed_ids(doc)).to eq([mix[:ticket].id])
          expect(checkbox_ids(doc)).to eq([mix[:ticket].id])
          expect(response.body).not_to include(mix[:conversation_row].id)
          expect(doc.css('.inbox-row__title').map { |title| title.text.strip }).not_to include(event_title)
        end
      end
    end

    it 'draws no period heading for the row that is gone' do
      mix_in(nord)

      expect(headings(inbox_of(nord))).to eq(['today'])
    end

    it 'finds the row by no search: not its author, not its title, not its event' do
      mix = mix_in(nord)
      ticket_title = in_org(nord) { mix[:ticket].notifiable.title }

      aggregate_failures do
        ['Zeisig', 'Budget-Giraffe', event_title].each do |words|
          doc = inbox_of(nord, search: words)
          expect(listed_ids(doc)).to eq([]), "search for #{words.inspect}"
          expect(doc.at_css('.inbox-empty')).to be_present
        end
        expect(listed_ids(inbox_of(nord, search: ticket_title))).to eq([mix[:ticket].id])
      end
    end

    it 'shows an empty list, not a hidden row, to a reader whose only row is about a conversation' do
      join(nord)
      conversation_notification_row(organisation: nord, recipient: reader, author: author, title: 'Budget-Giraffe')

      doc = inbox_of(nord)

      expect(listed_ids(doc)).to eq([])
      expect(doc.at_css('.inbox-empty')).to be_present
      expect(pill(doc)).to eq('')
    end

    it 'counts at "Ungelesen" what the list shows, on the page and in stats' do
      mix_in(nord, tickets: 3)

      doc = inbox_of(nord)
      get stats_organisation_notifications_path(nord), headers: json_headers

      aggregate_failures do
        expect(pill(doc)).to eq('3')
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include('total_count' => 3, 'unread_count' => 3, 'read_count' => 0,
                                                'archived_count' => 0, 'recent_count' => 3)
      end
    end

    it 'leaves the row out of the period headings, the search and both numbers in an organisation that never had conversations switched on' do
      mix_in(sued, tickets: 3)

      doc = inbox_of(sued)
      found = inbox_of(sued, search: 'Zeisig')
      get stats_organisation_notifications_path(sued), headers: json_headers

      aggregate_failures do
        expect(headings(doc)).to eq(['today'])
        expect(pill(doc)).to eq('3')
        expect(listed_ids(found)).to eq([])
        expect(response.parsed_body).to include('total_count' => 3, 'unread_count' => 3)
      end
    end

    it 'writes the number of the list into the pill after an action on a row' do
      mix = mix_in(nord, tickets: 3)

      patch mark_read_organisation_notification_path(nord, mix[:ticket]), headers: stream_headers

      expect(response).to have_http_status(:ok)
      expect(state_of(mix[:ticket])).to eq('read')
      expect(stream_pill(response.body)).to eq('2')
    end
  end

  describe 'the actions on everything, in the inbox of an organisation' do
    def read_conversation_row(org)
      row, = conversation_notification_row(organisation: org, recipient: reader, author: author, title: 'Budget-Giraffe gelesen')
      row.update_columns(state: 'read', read_at: 1.hour.ago)
      row
    end

    def read_ticket_row(mix)
      row = unread_ticket_rows(recipient: reader, project: mix[:project], count: 1).first
      row.update_columns(state: 'read', read_at: 1.hour.ago)
      row
    end

    it 'mark all as read reads the ticket and leaves the conversation unread' do
      mix = mix_in(nord)

      patch mark_all_read_organisation_notifications_path(nord), headers: stream_headers

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(state_of(mix[:ticket])).to eq('read')
        expect(state_of(mix[:conversation_row])).to eq('queued')
        expect(stream_pill(response.body)).to eq('')
      end
    end

    it 'mark all as read leaves the conversation unread in an organisation that never had conversations switched on as well' do
      mix = mix_in(sued)

      patch mark_all_read_organisation_notifications_path(sued), headers: stream_headers

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(state_of(mix[:ticket])).to eq('read')
        expect(state_of(mix[:conversation_row])).to eq('queued')
        expect(stream_pill(response.body)).to eq('')
      end
    end

    it 'archive all archives the read ticket and leaves both conversation rows' do
      mix = mix_in(nord)
      read_ticket = read_ticket_row(mix)
      read_conversation = read_conversation_row(nord)

      patch archive_all_organisation_notifications_path(nord), headers: stream_headers

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(state_of(read_ticket)).to eq('archived')
        expect(state_of(read_conversation)).to eq('read')
        expect(state_of(mix[:conversation_row])).to eq('queued')
        expect(state_of(mix[:ticket])).to eq('queued')
        expect(stream_pill(response.body)).to eq('1')
      end
    end

    it 'archive all leaves both conversation rows in an organisation that never had conversations switched on as well' do
      mix = mix_in(sued)
      read_ticket = read_ticket_row(mix)
      read_conversation = read_conversation_row(sued)

      patch archive_all_organisation_notifications_path(sued), headers: stream_headers

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(state_of(read_ticket)).to eq('archived')
        expect(state_of(read_conversation)).to eq('read')
        expect(state_of(mix[:conversation_row])).to eq('queued')
        expect(stream_pill(response.body)).to eq('1')
      end
    end

    # A group is the rows of one group key. No fanout puts a ticket and a
    # conversation into one group; the rows share a key here so that one
    # request meets both.
    def one_group(mix)
      key = mix[:conversation_row].group_key
      mix[:ticket].update_columns(group_key: key, group_count: 2)
      mix[:conversation_row].update_columns(group_count: 2)
    end

    it 'mark group read reads the ticket of the group and leaves the conversation unread' do
      mix = mix_in(nord)
      one_group(mix)

      patch mark_group_read_organisation_notification_path(nord, mix[:ticket]), headers: json_headers

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include('success' => true)
        expect(state_of(mix[:ticket])).to eq('read')
        expect(state_of(mix[:conversation_row])).to eq('queued')
      end
    end

    it 'mark group read leaves the conversation of the group unread in an organisation that never had conversations switched on as well' do
      mix = mix_in(sued)
      one_group(mix)

      patch mark_group_read_organisation_notification_path(sued, mix[:ticket]), headers: json_headers

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(state_of(mix[:ticket])).to eq('read')
        expect(state_of(mix[:conversation_row])).to eq('queued')
      end
    end

    it 'mark group read asked of a single conversation row leaves it unread, in either organisation' do
      nord_mix = mix_in(nord)
      sued_mix = mix_in(sued)

      patch mark_group_read_organisation_notification_path(nord, nord_mix[:conversation_row]), headers: json_headers
      nord_answer = [response.status, response.parsed_body['marked_count']]
      patch mark_group_read_organisation_notification_path(sued, sued_mix[:conversation_row]), headers: json_headers
      sued_answer = [response.status, response.parsed_body['marked_count']]

      aggregate_failures do
        expect(nord_answer).to eq([200, 0])
        expect(state_of(nord_mix[:conversation_row])).to eq('queued')
        expect(sued_answer).to eq([200, 0])
        expect(state_of(sued_mix[:conversation_row])).to eq('queued')
      end
    end
  end

  describe 'the inbox above the organisations' do
    def level_count(doc, org)
      link = doc.at_css(%(#all_inboxes_nav a[href="#{organisation_root_path(organisation_id: org.id)}"]))
      link.at_css('[data-unread-marker="count"]')&.text.to_s.strip
    end

    def organisation_options(doc) = doc.css('#inbox-organisation option').map { |option| option.text.strip }

    def stamp
      Notifications::InboxQuery.stamp(user: reader, reach: PersonalAccessToken::Reach.for_person(reader))
    end

    %w[grouped chronological].each do |view_mode|
      it "lists the tickets of both organisations and the conversation row of neither (#{view_mode})" do
        nord_mix = mix_in(nord)
        sued_mix = mix_in(sued)

        doc = inbox_above(view_mode: view_mode)

        aggregate_failures do
          expect(listed_ids(doc)).to contain_exactly(nord_mix[:ticket].id, sued_mix[:ticket].id)
          expect(checkbox_ids(doc)).to match_array(listed_ids(doc))
          expect(response.body).not_to include(nord_mix[:conversation_row].id)
          expect(response.body).not_to include(sued_mix[:conversation_row].id)
          expect(response.body).not_to include('Budget-Giraffe')
        end
      end
    end

    it 'narrowed to one organisation, lists its ticket alone, under one heading' do
      nord_mix = mix_in(nord)
      mix_in(sued)

      doc = inbox_above(org: nord.id)

      aggregate_failures do
        expect(listed_ids(doc)).to eq([nord_mix[:ticket].id])
        expect(headings(doc)).to eq(['today'])
        expect(pill(doc)).to eq('1')
      end
    end

    it 'finds neither conversation row by its author' do
      nord_mix = mix_in(nord)
      sued_mix = mix_in(sued)

      doc = inbox_above(search: 'Zeisig')

      aggregate_failures do
        expect(listed_ids(doc)).to eq([])
        expect(response.body).not_to include(nord_mix[:conversation_row].id)
        expect(response.body).not_to include(sued_mix[:conversation_row].id)
      end
    end

    it 'counts at "Ungelesen" what the list shows, while the level rows count both' do
      mix_in(nord, tickets: 3)
      mix_in(sued, tickets: 2)

      doc = inbox_above

      aggregate_failures do
        expect(pill(doc)).to eq('5') # the tickets of both organisations
        expect(level_count(doc, nord)).to eq('4') # 3 notifications + 1 message
        expect(level_count(doc, sued)).to eq('3') # 2 notifications + 1 message
        expect(organisation_options(doc)).to include('Nord GmbH (3)', 'Sued GmbH (2)')
      end
    end

    it 'writes the same numbers with the live redraw' do
      mix_in(nord, tickets: 3)
      mix_in(sued, tickets: 2)

      get all_inboxes_path(state_filters: every_state), headers: stream_headers
      expect(response).to have_http_status(:ok)
      nav = html(html(response.body).at_css('turbo-stream[target="all_inboxes_nav"] template').inner_html)

      aggregate_failures do
        expect(stream_pill(response.body)).to eq('5')
        expect(level_count(nav, nord)).to eq('4')
        expect(level_count(nav, sued)).to eq('3')
      end
    end

    it 'counts both in the switcher of another organisation' do
      mix_in(nord, tickets: 3)
      mix_in(sued, tickets: 2)

      doc = inbox_of(sued)

      aggregate_failures do
        expect(doc.at_css("#org_attention_count_#{nord.id}").text.strip).to eq('4')
        expect(pill(doc)).to eq('2')
      end
    end

    # The stamp says whether a list of the page could show something new. The
    # page draws it and Notifications::UnreadSignals sends it: both ask the
    # same method, so the two cannot disagree about a message.
    it 'does not move the stamp for a message, in either organisation' do
      mix_in(nord)
      mix_in(sued)
      before_any = stamp

      conversation_notification_row(organisation: nord, recipient: reader, author: author, title: 'Noch eine Giraffe')
      after_nord = stamp
      get all_inboxes_path(state_filters: every_state), headers: stream_headers
      drawn = response.headers['X-Inbox-Stamp']
      conversation_notification_row(organisation: sued, recipient: reader, author: author, title: 'Noch eine Giraffe')
      after_sued = stamp

      aggregate_failures do
        expect(response).to have_http_status(:ok)
        expect(after_nord).to eq(before_any)
        expect(drawn).to eq(before_any)
        expect(after_sued).to eq(before_any)
      end
    end

    it 'moves the stamp for a notification' do
      mix = mix_in(nord)
      mix_in(sued)
      before_any = stamp

      unread_ticket_rows(recipient: reader, project: mix[:project], count: 1)

      expect(stamp).not_to eq(before_any)
    end
  end
end
