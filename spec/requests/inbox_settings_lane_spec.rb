# frozen_string_literal: true

require 'rails_helper'

# What:  The settings of the notifications in the lane of an organisation's inbox
#        (?settings=1): drawn there and on the page of their own, one copy of sections
#        that each save a change at once (preferences-autosave, a JSON answer), the way
#        to them behind "···", and the answer of a form sent without JavaScript.
# Type:  Request spec.
# Why:   The lane and the page show the same sections, and the address decides which.
#        A save that failed must say so beside its section without the text of an
#        error, and a form without JavaScript must come back where it was sent from.
RSpec.describe 'The settings of the notifications in the lane of the inbox', type: :request do
  let(:organisation) { create(:organisation, name: 'Kanzlei Beispiel') }
  let(:user) { create(:user) }
  let(:scope) { 'views.organisations.notifications.preferences' }
  let(:all_view) { Inbox::MasterListPresenter::STATUS_VIEWS.fetch('all') }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation))
    sign_in user
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  def html = Nokogiri::HTML(response.body)

  def inbox(**query)
    get organisation_notifications_path(organisation, { state_filters: all_view }.merge(query))
  end

  def lane_params = JSON.parse(html.at_css('.inbox-page')['data-lane-params'])

  # The form of one section as the page drew it.
  def form(section) = html.at_css("[data-settings-section='#{section}'] form")

  def box(event_type, channel)
    html.at_css("input[type=checkbox][name='preferences[#{event_type}][#{channel}][enabled]']")
  end

  # Whether the event reaches the person on the channel in this organisation, as the delivery asks.
  def delivered?(event_type, channel)
    NotificationPreference.resolve_for(user: user, event_type: event_type, channel: channel).should_deliver_now?
  end

  # A stored row of the mail channel: of an organisation, or (nil) for all of them.
  def preference(organisation, event_type, enabled)
    NotificationPreference.create!(user: user, organisation: organisation, event_type: event_type, channel: 'email',
                                   enabled: enabled, frequency: enabled ? 'immediate' : 'never')
  end

  def json_patch(params)
    patch preferences_organisation_notifications_path(organisation), params: params,
                                                                     headers: { 'Accept' => 'application/json' }
  end

  describe 'the lane' do
    it 'opens with the settings on a full page' do
      inbox(settings: 1)

      expect(response).to have_http_status(:ok)
      expect(html.at_css('.inbox-page')['class']).to include('show-content')
      lane = html.at_css('turbo-frame#ticket_pane [data-inbox-settings-lane]')
      expect(lane).to be_present
      expect(lane.at_css('.inbox-lane-head').text).to include(I18n.t('views.organisations.notifications.index.settings'))
      expect(lane.at_css('[data-testid="notification-settings"]')).to be_present
    end

    it 'answers the frame of the lane with the settings alone' do
      get organisation_notifications_path(organisation, state_filters: all_view, settings: 1),
          headers: { 'Turbo-Frame' => 'ticket_pane' }

      expect(response).to have_http_status(:ok)
      expect(html.at_css('turbo-frame#ticket_pane [data-testid="notification-settings"]')).to be_present
      expect(html.at_css('#notifications_list_frame')).to be_nil
    end

    it 'shows a row named beside the settings: one thing stands in the lane' do
      notification = create(:notification, recipient: user, organisation: organisation)

      inbox(settings: 1, notification: notification.id)

      expect(response).to have_http_status(:ok)
      expect(html.at_css('.inbox-page')['class']).to include('show-content')
      expect(html.at_css('turbo-frame#ticket_pane').element_children).not_to be_empty
      expect(html.at_css('[data-inbox-settings-lane]')).to be_nil
    end

    it 'names the settings among the parameters of the lane, so the ✕ and Back take them out' do
      inbox

      expect(lane_params['selection']).to include(InboxHelper::INBOX_SETTINGS_PARAM)
      expect(lane_params['selection'].first).to eq('notification')
    end

    it 'leaves the lane shut without the parameter' do
      inbox

      expect(response).to have_http_status(:ok)
      expect(html.at_css('.inbox-page')['class']).not_to include('show-content')
      expect(html.at_css('[data-inbox-settings-lane]')).to be_nil
    end
  end

  describe 'the way to them' do
    # The address of the link is the page, which a browser without a script follows at
    # every width (below lg the lane is not drawn); the script opens the lane on a wide
    # screen from the lane's address beside it.
    it 'stands behind "···": the page without a script, the lane with the list state on a wide screen' do
      inbox(search: 'Angebot')

      link = html.at_css('#inbox_settings_link')
      expect(link['href']).to eq(preferences_organisation_notifications_path(organisation))
      lane = Rack::Utils.parse_nested_query(URI.parse(link['data-inbox-master-item-lane-url-value']).query)
      expect(lane).to include('settings' => '1', 'search' => 'Angebot', 'state_filters' => all_view)
      expect(link['data-turbo-frame']).to eq('ticket_pane')
      expect(link['data-controller']).to eq('inbox-master-item')
      expect(link['data-inbox-master-item-fullview-url-value'])
        .to eq(preferences_organisation_notifications_path(organisation))
    end

    it 'comes along with the answer of the search, and the search keeps the lane open' do
      inbox(settings: 1)
      expect(html.at_css('form.inbox-search input[type=hidden][name="settings"][value="1"]')).to be_present

      get organisation_notifications_path(organisation, state_filters: all_view, search: 'Angebot', settings: 1),
          headers: { 'Turbo-Frame' => 'notifications_list_frame' }

      stream = html.at_css('turbo-stream[action="replace"][target="inbox_settings_link"] template')
      expect(stream).to be_present
      lane = Nokogiri::HTML.fragment(stream.inner_html).at_css('a')['data-inbox-master-item-lane-url-value']
      expect(Rack::Utils.parse_nested_query(URI.parse(lane).query)).to include('search' => 'Angebot', 'settings' => '1')
    end
  end

  # The inbox above the organisations reads its list in a transaction of its own
  # (repeatable read), which the fixture transaction would nest.
  describe 'above the organisations', :real_transactions do
    it 'is not offered there' do
      other = create(:organisation)
      ActsAsTenant.with_tenant(other) do
        create(:membership, user: user, organisation: other, role: create(:admin_role, organisation: other))
      end

      get all_inboxes_path(state_filters: all_view)

      expect(response).to have_http_status(:ok)
      expect(html.at_css('#inbox_settings_link')).to be_nil
      expect(lane_params['selection']).not_to include(InboxHelper::INBOX_SETTINGS_PARAM)
    end
  end

  describe 'the sections' do
    it 'is one form per section, each saving itself and saying whom it applies to' do
      inbox(settings: 1)

      sections = html.css('[data-testid="notification-settings"] [data-settings-section]')
      expect(sections.map { |section| section['data-settings-section'] })
        .to eq(%w[tickets ticket_mails conversations projects_documents system code_index])
      sections.each do |section|
        expect(section['data-controller']).to eq('preferences-autosave')
        expect(section.css('form').size).to eq(1)
        expect(section.at_css('[role="status"][data-preferences-autosave-target="status"]')).to be_present
      end
      expect(sections.first.text).to include(I18n.t("#{scope}.scope_all"))
      expect(sections.last.text).to include(I18n.t("#{scope}.scope_organisation", organisation: 'Kanzlei Beispiel'))
    end

    it 'draws every setting as a box with a tick named for a screen reader, without the old button at the end' do
      inbox(settings: 1)

      boxes = html.css('[data-testid="notification-settings"] input[type="checkbox"]')
      expect(boxes).not_to be_empty
      expect(html.css('[data-testid="notification-settings"] [role="switch"]')).to be_empty
      boxes.each { |box| expect(html.at_css("##{box['aria-labelledby']}").text).to be_present }
      email = I18n.t("#{scope}.event_channel_label", event: I18n.t('notifications.titles.index_failed'),
                                                     channel: I18n.t("#{scope}.th_email"))
      labelled = boxes.find { |box| box['name'] == 'preferences[index_failed][email][enabled]' }
      expect(html.at_css("##{labelled['aria-labelledby']}").text).to eq(email)
      expect(html.css('[data-testid="notification-settings"] noscript button[type=submit]').size).to eq(6)
    end

    it 'asks about the mail of messages' do
      inbox(settings: 1)

      sections = html.css('[data-settings-section]').map { |section| section['data-settings-section'] }
      expect(sections).to eq(%w[tickets ticket_mails conversations projects_documents system code_index])
    end

    # The page and the write go by one list (User::NotificationSettings::TICKET_SWITCHES):
    # what is drawn is what a save of the section writes.
    it 'draws the four ticket switches in their order, each as stored' do
      user.update!(preferences: { 'ticket_notifications' => { 'on_comment' => false, 'on_status_change' => true } })

      inbox(settings: 1)

      boxes = html.css('[data-settings-section="tickets"] input[type="checkbox"]')
      expect(boxes.map { |box| [box['name'], box['checked'].present?] })
        .to eq([['ticket_notifications[on_status_change]', true], ['ticket_notifications[on_priority_change]', true],
                ['ticket_notifications[on_comment]', false], ['ticket_notifications[auto_follow_created]', true]])
    end
  end

  # A box of the table of events shows the setting the delivery applies
  # (NotificationPreference.resolve_for): a channel without a row of its own is on. A
  # section sends every box it draws, so a box drawn empty where its channel is on
  # wrote "off" with one change for every channel of the section the person never touched.
  describe 'the boxes of the table of events' do
    it 'shows what applies here: the row of this organisation, else the one for every organisation, else on' do
      preference(organisation, 'document_added', false)
      preference(nil, 'system_message', false)
      preference(nil, 'index_failed', false)
      preference(organisation, 'index_failed', true)

      inbox(settings: 1)

      expect(box('document_added', 'in_app')['checked']).to be_present
      expect(box('document_added', 'email')['checked']).to be_nil
      expect(box('system_message', 'email')['checked']).to be_nil
      expect(box('index_failed', 'email')['checked']).to be_present
    end

    # The suppressor holds back a row that is on but never delivered (frequency 'never', as
    # rows of older settings may be): drawn ticked, a change of another box of its section
    # wrote it on and immediate.
    it 'shows a channel held back by its frequency as off and keeps it held back' do
      NotificationPreference.create!(user: user, organisation: organisation, event_type: 'system_message',
                                     channel: 'email', enabled: true, frequency: 'never')
      NotificationPreference.create!(user: user, organisation: nil, event_type: 'system_message',
                                     channel: 'in_app', enabled: true, frequency: 'never')
      inbox(settings: 1)
      expect([box('system_message', 'email')['checked'], box('system_message', 'in_app')['checked']]).to all(be_nil)

      json_patch(fields_of(form('system'), flipped: 'preferences[system_message][in_app][enabled]'))

      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(delivered?('system_message', 'email')).to be(false)
      expect(delivered?('system_message', 'in_app')).to be(true)
    end

    it 'changes the one box clicked and leaves the channels nobody touched on' do
      inbox(settings: 1)

      json_patch(fields_of(form('projects_documents'), flipped: 'preferences[document_added][email][enabled]'))

      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect([delivered?('document_added', 'in_app'), delivered?('project_announcement', 'in_app'),
              delivered?('project_announcement', 'email')]).to all(be(true))
      expect(delivered?('document_added', 'email')).to be(false)
    end
  end

  # The mails about a ticket, one box each: the row the unsubscribe link of such a mail writes.
  # Whether the ticket stands in the list of the notifications is the section above it.
  describe 'the boxes of the mails about tickets' do
    let(:mails) { Notifications::Constants::TICKET_MAIL_EVENT_TYPES }

    # Whoever makes another event leave as a mail at once gives it a box, or nobody can stop it
    # but over the link in the mail. The mention is a constant without a writer.
    it 'has a box for every mail that leaves at once' do
      expect(mails).to match_array(Notifications::Constants::IMMEDIATE_DELIVERY_EVENTS - ['mention'])
    end

    it 'draws one per mail and none for the list, each as it applies here, named as the unsubscribe page names it' do
      preference(organisation, 'ticket_commented', false)
      preference(nil, 'ticket_blocker', false)
      preference(nil, 'ticket_assigned', false)
      preference(organisation, 'ticket_assigned', true)
      preference(create(:organisation), 'ticket_status_changed', false)

      inbox(settings: 1)

      boxes = form('ticket_mails').css('input[type=checkbox]')
      expect(boxes.map { |drawn| [drawn['name'], drawn['checked'].present?] })
        .to eq([['preferences[ticket_status_changed][email][enabled]', true], ['preferences[ticket_blocker][email][enabled]', false],
                ['preferences[ticket_commented][email][enabled]', false], ['preferences[ticket_assigned][email][enabled]', true]])
      expect(boxes.map { |drawn| html.at_css("##{drawn['aria-labelledby']}").text.strip })
        .to eq(mails.map { |event_type| I18n.t("notifications.titles.#{event_type}") })
    end

    # A save writes every channel of an event it was not told about as off
    # (UpdatePreferencesService), and this section draws no box for the list.
    it 'saves the one box clicked, for the mail alone' do
      inbox(settings: 1)

      json_patch(fields_of(form('ticket_mails'), flipped: 'preferences[ticket_blocker][email][enabled]'))

      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(mails.index_with { |event_type| delivered?(event_type, 'email') })
        .to eq('ticket_status_changed' => true, 'ticket_blocker' => false, 'ticket_commented' => true, 'ticket_assigned' => true)
      expect(NotificationPreference.where(user: user).pluck(:channel).uniq).to eq(['email'])
      expect(NotificationPreference.where(user: user).pluck(:organisation_id).uniq).to eq([organisation.id])
    end
  end

  describe 'saving a section at once' do
    it 'stores the ticket settings and answers JSON' do
      json_patch(ticket_notifications: { on_status_change: '1', on_priority_change: '0',
                                         on_comment: '1', auto_follow_created: '1' })

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(user.reload.preferences.dig('ticket_notifications', 'on_priority_change')).to be(false)
    end

    it 'stores every ticket switch the section sent, and a switch it left out as off' do
      json_patch(ticket_notifications: { on_comment: '1', auto_follow_created: '1' })

      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(user.reload.preferences['ticket_notifications'])
        .to eq('on_status_change' => false, 'on_priority_change' => false, 'on_comment' => true, 'auto_follow_created' => true)
    end

    # A word where the boxes of the section should be is no section. Until 2026-12-12
    # it was asked for its boxes all the same, and the request ended in a 500.
    it 'ignores a ticket section that is a word, and writes nothing' do
      json_patch(ticket_notifications: 'on')

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(user.reload.preferences['ticket_notifications']).to be_nil
    end

    # A section without a box is no save of the section: taken for one, it would
    # switch off all four (a switch left out is off).
    it 'ignores an empty ticket section, and writes nothing' do
      user.update!(preferences: { 'ticket_notifications' => { 'on_comment' => true } })

      patch preferences_organisation_notifications_path(organisation), params: { ticket_notifications: {} },
                                                                       headers: { 'Accept' => 'application/json' },
                                                                       as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(user.reload.preferences['ticket_notifications']).to eq('on_comment' => true)
    end

    it 'ignores a ticket section that is a list, and writes nothing' do
      json_patch(ticket_notifications: ['1'])

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      expect(user.reload.preferences['ticket_notifications']).to be_nil
    end

    it 'stores a section of the table of events and leaves the others alone' do
      NotificationPreference.create!(user: user, organisation: organisation, event_type: 'system_message',
                                     channel: 'email', enabled: true, frequency: 'immediate')

      json_patch(preferences: {
                   'document_added' => { 'in_app' => { 'enabled' => '1' }, 'email' => { 'enabled' => '0' } },
                   'project_announcement' => { 'in_app' => { 'enabled' => '0' }, 'email' => { 'enabled' => '1' } }
                 })

      expect(response.parsed_body).to eq('success' => true, 'errors' => [])
      rows = NotificationPreference.where(user: user, organisation: organisation)
      expect(rows.find_by(event_type: 'document_added', channel: 'email').enabled).to be(false)
      expect(rows.find_by(event_type: 'project_announcement', channel: 'email').enabled).to be(true)
      expect(rows.find_by(event_type: 'system_message', channel: 'email').enabled).to be(true)
    end

    it 'says that it failed without the text of the error' do
      allow(Notifications::UpdatePreferencesService).to receive(:call)
        .and_return(success: false, error: 'Failed to update preferences: PG::Error at notification_preferences')

      json_patch(preferences: { 'system_message' => { 'in_app' => { 'enabled' => '1' } } })

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq('success' => false,
                                         'errors' => [I18n.t('flash.notifications.event_settings_failed')])
    end

    # In production an unexpected error of the actor is a failure carrying the exception's
    # own text (BaseActor#handle_unexpected_error, code :internal_error).
    it 'says that the mail question failed without the text of an unexpected error' do
      failure = Actors::BaseActor::Result.new(success: false, code: :internal_error,
                                              errors: ['PG::ConnectionBad: connection to server failed'])
      allow(Actors::SetConversationMail).to receive(:call).and_return(failure)
      choice = (User::NotificationSettings::CONVERSATION_MAIL_CHOICES - [user.notification_settings.conversation_mail]).first

      json_patch(conversation_notifications: { mail: choice })

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq('success' => false,
                                         'errors' => [I18n.t('flash.notifications.conversation_settings_failed')])
    end
  end

  describe 'a form sent without JavaScript' do
    it 'comes back into the lane it was sent from' do
      patch preferences_organisation_notifications_path(organisation),
            params: { return_to: 'lane', ticket_notifications: { on_comment: '0' } }

      expect(response).to redirect_to(organisation_notifications_path(organisation, state_filters: all_view, settings: 1))
      expect(flash[:notice]).to eq(I18n.t('flash.notifications.ticket_settings_saved'))
    end

    # A form of the lane carries the list beside it, so the answer leads back to that
    # list with the settings open, not to a bare inbox.
    it 'comes back into the lane beside the list it was sent from, with its search and view' do
      unread = Inbox::MasterListPresenter::STATUS_VIEWS.fetch('unread')
      inbox(settings: 1, search: 'Angebot', state_filters: unread)

      patch form('tickets')['action'], params: fields_of(form('tickets'))

      back = URI.parse(response.location)
      expect(back.path).to eq(organisation_notifications_path(organisation))
      expect(Rack::Utils.parse_nested_query(back.query))
        .to eq('settings' => '1', 'search' => 'Angebot', 'state_filters' => unread)
    end

    it 'comes back to the page otherwise, the answer in the reader\'s language' do
      patch preferences_organisation_notifications_path(organisation),
            params: { return_to: 'page', preferences: { 'system_message' => { 'in_app' => { 'enabled' => '1' } } } }

      expect(response).to redirect_to(preferences_organisation_notifications_path(organisation))
      expect(flash[:notice]).to eq(I18n.t('flash.notifications.event_settings_saved'))
    end

    it 'takes no other place to return to' do
      patch preferences_organisation_notifications_path(organisation),
            params: { return_to: 'https://example.com/elsewhere', ticket_notifications: { on_comment: '1' } }

      expect(response).to redirect_to(preferences_organisation_notifications_path(organisation))
    end
  end

  describe 'the page of the settings' do
    it 'shows the same sections and leads a wide screen into the lane' do
      get preferences_organisation_notifications_path(organisation)

      expect(response).to have_http_status(:ok)
      hop = html.at_css('[data-controller="inbox-settings-page"]')
      lane = Rack::Utils.parse_nested_query(URI.parse(hop['data-inbox-settings-page-lane-url-value']).query)
      expect(lane).to eq('settings' => '1', 'state_filters' => all_view)
      expect(hop.at_css('.width-capped [data-testid="notification-settings"]')).to be_present
      expect(hop.css('form input[name="return_to"]').map { |field| field['value'] }.uniq).to eq(['page'])
    end

    # The link behind "···" names the lane as its frame (_settings_link). Clicked before its
    # script listens, Turbo asks this page into the lane, where it has no frame of its own.
    it 'answers a request for the frame of the lane with a full visit of the page' do
      get preferences_organisation_notifications_path(organisation), headers: { 'Turbo-Frame' => 'ticket_pane' }

      expect(response).to have_http_status(:ok)
      expect(html.at_css('meta[name="turbo-visit-control"][content="reload"]')).to be_present
      expect(html.at_css('[data-testid="notification-settings"]')).to be_nil
    end
  end
end
