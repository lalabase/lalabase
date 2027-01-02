# frozen_string_literal: true

require 'rails_helper'

# What: the door behind the unsubscribe link at the foot of a notification mail, for somebody
#   without a session. The link shows a page; only its button switches off. For the mail about
#   new messages in a conversation the button sets the one setting of that mail to "never" (for
#   every organisation of the person) and the page says so and leads to the settings; for every
#   other mail it switches off its event by mail in the link's organisation. The mails about a
#   ticket are followed further: to the next thing that happens to the ticket, and back over the
#   settings.
# Why: the link carries no session, only a signed token, and a mail scanner opens it before the
#   person does. A GET must change nothing, a token that is forged or ran out must change
#   nothing, and the button must switch off exactly what the mail said it would. For the mails
#   about a ticket it stored the answer and nobody asked for it: the next one came all the same.
# How: the conversation link and the links of the ticket mails are read out of a mail as the
#   mailer draws it; the other tokens are signed the way the mailer signs them.
RSpec.describe 'The unsubscribe link of a notification mail', :ci_guard, type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organisation) { create(:organisation) }
  let(:author) { member }
  let(:reader) { member }
  let(:page_scope) { 'views.notification_unsubscribes.show' }

  before do
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  def member
    user = create(:user)
    create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
    user
  end

  def token_for(user, event_type, key: Rails.application.secret_key_base, exp: 1.year.from_now)
    JWT.encode({ user_id: user.id, event_type: event_type, organisation_id: organisation.id, exp: exp.to_i },
               key, 'HS256')
  end

  # The address the foot of a real mail about new messages leads to.
  def link_from_mail
    conversation = create(:conversation, creator: author, title: 'Budget')
    [author, reader].each { |user| create(:conversation_participant, conversation: conversation, user: user) }
    post = Actors::PostToConversation.call(conversation: conversation, params: { body: 'Hallo' },
                                           current_user: author).resource
    row = create(:notification, recipient: reader, organisation: organisation, project: nil, notifiable: conversation,
                                event_type: Notifications::Constants::EVENT_TYPE_CONVERSATION_POSTED,
                                channel: Notifications::Constants::CHANNEL_EMAIL, payload: { 'post_ids' => [post.id] })
    html = Nokogiri::HTML(NotificationMailer.conversation_posts(row).html_part.decoded)
    text = I18n.t('notification_mailer.conversation_posts.footer.unsubscribe_type', locale: reader.language_preference)
    href = html.css('a').find { |link| link.text.squish == text }&.[]('href')
    expect(href).to be_present
    URI.parse(href).request_uri
  end

  def setting_of(user) = user.reload.notification_settings.conversation_mail

  describe 'the mail about new messages' do
    it 'shows a page on the link and changes nothing; the button sets "never" and the page says so' do
      address = link_from_mail

      get address
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("#{page_scope}.conversation_explanation"))
      expect(response.body).to include(I18n.t("#{page_scope}.unsubscribe"))
      expect(setting_of(reader)).to eq('when_away')

      patch address
      expect(response).to redirect_to(address)
      expect(setting_of(reader)).to eq('never')
      expect(setting_of(author)).to eq('when_away')

      follow_redirect!
      expect(response.body).to include(I18n.t("#{page_scope}.conversation_off"))
      expect(response.body).to include(I18n.t("#{page_scope}.settings_link"))
      expect(response.body).to include(preferences_organisation_notifications_path(organisation))
      expect(response.body).not_to include(I18n.t("#{page_scope}.unsubscribe"))
    end

    # The page has no session, so without the language in the link it took the browser's.
    it 'opens in the language of the mail, whatever the browser asks for, and keeps it after the button' do
      reader.update!(language_preference: 'en')
      address = link_from_mail
      expect(Rack::Utils.parse_query(URI.parse(address).query)['locale']).to eq('en')

      get address, headers: { 'Accept-Language' => 'de' }
      expect(response.body).to include(I18n.t("#{page_scope}.conversation_explanation", locale: :en))
      action = Nokogiri::HTML(response.body).at_css('main form, form[action*="unsubscribe"]')&.[]('action')
      expect(Rack::Utils.parse_query(URI.parse(action).query)['locale']).to eq('en')

      patch action, headers: { 'Accept-Language' => 'de' }
      follow_redirect!(headers: { 'Accept-Language' => 'de' })
      expect(response.body).to include(I18n.t("#{page_scope}.conversation_off", locale: :en))
    end

    it 'writes no row of the notification preferences' do
      address = link_from_mail

      expect { patch address }.not_to change(NotificationPreference, :count)
    end
  end

  describe 'a token that is no good' do
    let(:event) { Notifications::Constants::EVENT_TYPE_CONVERSATION_POSTED }

    it 'changes nothing when it is signed with another key' do
      forged = token_for(reader, event, key: 'not-the-secret-key-base')

      get unsubscribe_notifications_path(token: forged)
      expect(response).to have_http_status(:bad_request)
      patch unsubscribe_notifications_path(token: forged)

      expect(response).to have_http_status(:bad_request)
      expect(setting_of(reader)).to eq('when_away')
    end

    it 'changes nothing once it ran out' do
      expired = token_for(reader, event, exp: 1.minute.ago)

      patch unsubscribe_notifications_path(token: expired)

      expect(response).to have_http_status(:bad_request)
      expect(setting_of(reader)).to eq('when_away')
    end
  end

  describe 'the mail of any other event' do
    let(:event) { 'document_added' }

    it 'shows a page on the link, and the button switches that event off by mail in the organisation' do
      address = unsubscribe_notifications_path(token: token_for(reader, event))

      get address
      expect(response).to have_http_status(:ok)
      expect(NotificationPreference.where(user: reader)).to be_empty

      patch address
      preference = NotificationPreference.find_by!(user: reader, organisation: organisation, event_type: event)
      expect(preference).to have_attributes(channel: 'email', enabled: false)
      expect(setting_of(reader)).to eq('when_away')

      follow_redirect!
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(I18n.t("#{page_scope}.settings_link"))
    end

    # The notice stands above the page's own sentence: both name the event by its
    # title in the page's language, never by its key.
    it 'names the event by its title in the notice after the button' do
      address = unsubscribe_notifications_path(token: token_for(reader, event), locale: 'de')

      patch address
      follow_redirect!

      notice = I18n.t('flash.notification_unsubscribes.unsubscribed', locale: :de,
                                                                      event_type: I18n.t("notifications.titles.#{event}", locale: :de))
      expect(CGI.unescapeHTML(response.body)).to include(notice)
      expect(response.body).not_to include(event.humanize)
    end

    # The button is a Turbo form, and Turbo draws no answer that is plain text: the person
    # would press it and see nothing.
    it 'says so on the page when the event could not be switched off' do
      address = unsubscribe_notifications_path(token: token_for(reader, event), locale: 'de')
      allow(Notifications::UpdatePreferencesService).to receive(:call).and_return({ success: false, error: 'down' })

      patch address
      expect(response).to redirect_to(address)

      follow_redirect!
      expect(response.body).to include(I18n.t('flash.notification_unsubscribes.processing_error', locale: :de))
      expect(response.body).to include(I18n.t("#{page_scope}.unsubscribe", locale: :de))
      expect(response.body).not_to include('data-testid="unsubscribe-state"')
    end

    # Two saves of one moment can leave two rows for one event (the unique index takes a
    # NULL for distinct). Every delivery goes by the one written last, so the page has to.
    describe 'while two rows stand for it' do
      let(:address) { unsubscribe_notifications_path(token: token_for(reader, event), locale: 'de') }

      def twin(enabled:, written:)
        build(:notification_preference, user: reader, organisation: organisation, event_type: event, channel: 'email',
                                        enabled: enabled, frequency: 'immediate', created_at: written, updated_at: written)
          .tap { |row| row.save!(validate: false) }
      end

      def delivered?
        NotificationPreference.delivered_without_scope(user: reader, organisation: organisation, event_types: [event],
                                                       channels: ['email']).dig(event, 'email')
      end

      it 'offers the button while the row written last delivers the mail, and the button stops it' do
        twin(enabled: false, written: 2.days.ago)
        twin(enabled: true, written: 1.day.ago)

        get address
        expect(response.body).to include(I18n.t("#{page_scope}.unsubscribe", locale: :de))
        expect(response.body).not_to include('data-testid="unsubscribe-state"')

        patch address
        expect(response).to redirect_to(address)
        expect(delivered?).to be(false)
        expect(NotificationPreference.where(user: reader, event_type: event).count).to eq(1)

        follow_redirect!
        expect(response.body).to include('data-testid="unsubscribe-state"')
      end

      it 'says the mail is off when the row written last says so, whichever was stored first' do
        twin(enabled: false, written: 1.day.ago)
        twin(enabled: true, written: 2.days.ago)
        expect(delivered?).to be(false)

        get address
        expect(response.body).to include('data-testid="unsubscribe-state"')
      end

      it 'says the mail is off when the row written last was stored last' do
        twin(enabled: true, written: 2.days.ago)
        twin(enabled: false, written: 1.day.ago)

        get address
        expect(response.body).to include('data-testid="unsubscribe-state"')
      end
    end
  end

  # From a mail about a ticket over its link and the button to the next thing that happens to
  # the ticket. Until 2026-12-31 the page said "no more mails" and stored it, and the fanout
  # never asked for it: a ticket went by the switches of the settings alone.
  #
  # A second follower gets every mail of an example too and presses nothing: their mail is the
  # proof that the next one would have gone out.
  describe 'the mail about a ticket' do
    include_context 'with the chain of a notification mail'

    let(:other_reader) { member('Cleo', 'Leserin') }
    let(:ticket) { followed_ticket(project) }

    before { ticket }

    # A ticket both readers follow, in a project whose fields a change can go through twice.
    def followed_ticket(project)
      ActsAsTenant.with_tenant(project.organisation) do
        { 'status' => %w[open wip done], 'priority' => %w[low high urgent] }.each do |name, values|
          options = values.map { |value| { 'value' => value, 'labels' => { 'de' => value } } }
          create(:ticket_attribute_definition, project: project, name: name, field_type: 'select',
                                               options: { 'allowed_values' => options })
        end
        create(:ticket, project: project, organisation: project.organisation, creator: writer, title: 'Regal wackelt',
                        custom_attributes: { 'status' => 'open', 'priority' => 'low' }).tap do |ticket|
          [reader, other_reader].each { |person| NotificationSubscription.system_subscribe(user: person, item: ticket) }
          run_the_chain
          mails.clear
        end
      end
    end

    # What a page of the application writes, over the outbox to the mails. `turn` is 0 for the
    # first time and 1 for the second, which has to change something again.
    def happen(event, turn: 0, to: ticket)
      ActsAsTenant.with_tenant(to.organisation) do
        case event
        when 'ticket_commented' then comment(to, "Kommentar #{turn + 1}")
        when 'ticket_assigned' then assign(to, reader, again: turn.positive?)
        when 'ticket_status_changed' then change(to, 'field' => 'status', 'value' => %w[wip done][turn])
        when 'ticket_blocker' then change(to, 'field' => 'priority', 'value' => %w[high urgent][turn])
        end
        run_the_chain
      end
    end

    # On the ticket as a request loads it, not on the object that was just created.
    def comment(ticket, text)
      params = ActionController::Parameters.new(content: text).permit!
      expect(Actors::SavePost.new(ticket: Ticket.find(ticket.id), params: params, current_user: writer).call).to be_success
    end

    def assign(ticket, person, again: false)
      change(ticket, 'field' => 'assignees', 'remove' => [person.id]) if again
      change(ticket, 'field' => 'assignees', 'add' => [person.id])
    end

    def change(ticket, entry)
      expect(Actors::ApplyTicketChanges.call(project: ticket.project, ticket_ids: [ticket.id], current_user: writer,
                                             changes: [entry])).to be_success
    end

    def mailed = mails.flat_map(&:to)

    # Opens the link of the one mail this person got, presses the button and forgets the mails.
    def unsubscribe(person)
      mail = mails.find { |one| one.to == [person.email] }
      address = mail.text_part.decoded[%r{https?://[^/\s]+(/unsubscribe/notifications\S+)}, 1]
      get address
      expect(response.body).to include(I18n.t("#{page_scope}.unsubscribe", locale: person.language_preference))
      patch address
      follow_redirect!
      expect(response.body).to include('data-testid="unsubscribe-state"')
      mails.clear
    end

    # How often the list of the notifications told this person of the event: a second one folds
    # into the row of the first.
    def told_in_the_list(person, event)
      Notification.where(recipient: person, notifiable: ticket, event_type: event, channel: 'in_app').sum(:group_count)
    end

    %w[ticket_commented ticket_assigned ticket_status_changed ticket_blocker].each do |event|
      it "stops the next mail of the kind #{event} for whoever pressed the button, and the list goes on" do
        happen(event)
        expect(mailed).to contain_exactly(reader.email, other_reader.email)
        unsubscribe(reader)

        happen(event, turn: 1)

        expect(mailed).to eq([other_reader.email])
        expect([told_in_the_list(reader, event), told_in_the_list(other_reader, event)]).to eq([2, 2])
      end
    end

    it 'stops that kind of mail and no other' do
      happen('ticket_commented')
      unsubscribe(reader)

      %w[ticket_assigned ticket_status_changed ticket_blocker].each { |event| happen(event) }

      expect(mailed.count(reader.email)).to eq(3)
    end

    it 'stops it in the organisation the mail came from and in no other' do
      elsewhere = create(:organisation, name: 'Süd GmbH')
      ticket_elsewhere = ActsAsTenant.with_tenant(elsewhere) do
        role = create(:admin_role, organisation: elsewhere)
        [writer, reader, other_reader].each { |person| create(:membership, user: person, organisation: elsewhere, role: role) }
        followed_ticket(create(:project, organisation: elsewhere))
      end
      happen('ticket_commented')
      unsubscribe(reader)

      happen('ticket_commented', to: ticket_elsewhere)

      expect(ticket_elsewhere.organisation_id).to eq(elsewhere.id)
      expect(mailed).to contain_exactly(reader.email, other_reader.email)
    end

    # The settings show and write the very row the button wrote, so whoever pressed it finds the
    # mail there, and a tick is enough. The section is sent as it was drawn, with that one box.
    it 'leaves the box of that mail empty in the settings, and a tick there brings the mail back' do
      happen('ticket_commented')
      unsubscribe(reader)
      sign_in reader

      get organisation_notifications_path(organisation, settings: 1)
      form = Nokogiri::HTML(response.body).at_css("[data-settings-section='ticket_mails'] form")
      empty = form.css('input[type=checkbox]').reject { |box| box['checked'] }.pluck('name')
      expect(empty).to eq(['preferences[ticket_commented][email][enabled]'])
      patch form['action'], params: fields_of(form, flipped: empty.first), headers: { 'Accept' => 'application/json' }
      happen('ticket_commented', turn: 1)

      expect(mailed).to contain_exactly(reader.email, other_reader.email)
    end

    # A save of the section stores every box of it, so the mail about a comment stands there as
    # on for this organisation, and that row decides before the one for every organisation.
    it 'stays away from an address that refused one, also for somebody who saved the settings before' do
      sign_in reader
      get organisation_notifications_path(organisation, settings: 1)
      form = Nokogiri::HTML(response.body).at_css("[data-settings-section='ticket_mails'] form")
      patch form['action'], params: fields_of(form, flipped: 'preferences[ticket_blocker][email][enabled]'),
                            headers: { 'Accept' => 'application/json' }
      happen('ticket_commented')
      expect(mailed).to contain_exactly(reader.email, other_reader.email)
      refused = EmailLog.joins(:notification).find_by!(notifications: { recipient_id: reader.id })
      refused.update!(provider_message_id: 'refused')
      EmailLog.record_bounce!('refused', { type: 'Permanent', reason: 'No such mailbox', diagnostic_code: '550' })
      mails.clear

      happen('ticket_commented', turn: 1)

      expect(mailed).to eq([other_reader.email])
    end
  end
end
