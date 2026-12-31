# frozen_string_literal: true

require 'rails_helper'

# What:  the mail about a ticket whose priority or status somebody changed: from the change to
#        the delivered mail, in its HTML and its text part, in German and in English.
# Why:   the mail about a changed priority reached nobody. The mailer asked the notification
#        for a reader it does not have (`action_url`), so every delivery failed, and the specs
#        of the mail gave their records that reader themselves. It would have called the ticket
#        blocked. The mail about a changed status had the same fault and was never enqueued.
#        Both looked for the two values where the fanout writes none.
# How:   a change goes through the actor of the board, the outbox, the fanout and
#        EmailDeliveryJob to the delivery (spec/support/notification_mail_chain.rb).
RSpec.describe 'The mail about a changed ticket', type: :mailer do
  include_context 'with the chain of a notification mail'

  let(:ticket) do
    create(:ticket, project: project, organisation: organisation, creator: writer, title: 'Regal wackelt',
                    custom_attributes: { 'status' => 'open', 'priority' => 'low' })
  end

  before do
    define_field('status', 'Status', 'State', 'open' => %w[offen open], 'wip' => ['in Arbeit', 'in progress'])
    define_field('priority', 'Dringlichkeit', 'Urgency', 'low' => %w[niedrig low], 'high' => %w[dringend urgent])
    NotificationSubscription.system_subscribe(user: reader, item: ticket)
    run_the_chain
    mails.clear
  end

  # A field as a project configures it: a label of its own and labelled options.
  def define_field(name, german, english, options)
    create(:ticket_attribute_definition, project: project, name: name, field_type: 'select',
                                         labels: { 'de' => german, 'en' => english },
                                         options: { 'allowed_values' => options.map do |value, (de, en)|
                                           { 'value' => value, 'labels' => { 'de' => de, 'en' => en } }
                                         end })
  end

  # The write of the board, for one ticket or for several. nil takes the value away.
  def write(field, value, tickets: [ticket])
    entry = { 'field' => field }.merge(value.nil? ? { 'clear' => true } : { 'value' => value })
    expect(Actors::ApplyTicketChanges.call(project: project, ticket_ids: tickets.map(&:id), current_user: writer,
                                           changes: [entry])).to be_success
  end

  def change(...)
    write(...)
    run_the_chain
  end

  # A second ticket the reader follows, with the values of the first.
  def another_ticket
    create(:ticket, project: project, organisation: organisation, creator: writer, title: 'Tür klemmt',
                    custom_attributes: ticket.custom_attributes).tap do |other|
      NotificationSubscription.system_subscribe(user: reader, item: other)
      run_the_chain
      mails.clear
    end
  end

  { 'de' => { priority: { subject: 'Priorität geändert: Regal wackelt',
                          sentence: 'Ada Autorin hat die Priorität des Tickets',
                          values: 'Dringlichkeit: niedrig → dringend' },
              status: { subject: 'Status geändert: Regal wackelt',
                        sentence: 'Ada Autorin hat den Status des Tickets',
                        values: 'Status: offen → in Arbeit' } },
    'en' => { priority: { subject: 'Priority changed: Regal wackelt',
                          sentence: 'Ada Autorin changed the priority of ticket',
                          values: 'Urgency: low → urgent' },
              status: { subject: 'Status changed: Regal wackelt',
                        sentence: 'Ada Autorin changed the status of ticket',
                        values: 'State: open → in progress' } } }.each do |language, changes|
    { priority: 'high', status: 'wip' }.each do |field, value|
      it "tells a follower in #{language} who changed the #{field}, from what to what" do
        reader.update!(language_preference: language)

        change(field.to_s, value)

        expected = changes.fetch(field)
        expect(mail.to).to eq([reader.email])
        expect(mail.subject).to eq(expected[:subject])
        words_of(mail).each do |words|
          expect(words).to include(expected[:sentence], expected[:values], "##{ticket.number}", 'Regal wackelt', 'Regalbau')
          expect(words).not_to match(/translation missing/i)
        end
      end
    end
  end

  # A changed priority is stored as the event `ticket_blocker`, whatever the new value is.
  it 'never calls a ticket blocked because its priority changed' do
    reader.update!(language_preference: 'de')

    change('priority', 'high')

    expect([mail.subject, *words_of(mail)].join(' ')).not_to match(/block/i)
  end

  it 'leads to the notification, which opens the ticket, from both parts' do
    change('priority', 'high')

    row = Notification.find_by!(recipient: reader, channel: 'email', event_type: 'ticket_blocker')
    address = button_address(mail)
    expect(address).to eq("http://www.example.com#{open_organisation_notification_path(organisation, row, source: 'email')}")
    expect(mail.text_part.decoded).to include(address)
  end

  # The words of a missing value are the ones of the ticket's timeline.
  { 'de' => 'ohne', 'en' => '–' }.each do |language, nothing|
    it "says in #{language} that a priority was set for the first time, or taken away" do
      reader.update!(language_preference: language)
      ticket.update_columns(custom_attributes: { 'status' => 'open' })

      change('priority', 'high')
      expect(words_of(mail)).to all(include("#{nothing} → #{language == 'de' ? 'dringend' : 'urgent'}"))

      mails.clear
      change('priority', nil)
      expect(words_of(mail)).to all(include("#{language == 'de' ? 'dringend' : 'urgent'} → #{nothing}"))
    end
  end

  # What the mail says is read when it is drawn, in a job, and what it names may be gone by then.
  describe 'what is gone before the mail is drawn' do
    before { reader.update!(language_preference: 'de') }

    # A change whose rows stand and whose mail has not left yet.
    def changed_and_waiting(field, value)
      write(field, value)
      fan_out
      Notification.where(recipient: reader, channel: 'email').sole
    end

    it 'tells the change without a name once the account behind it is gone' do
      changed_and_waiting('priority', 'high').update_columns(actor_id: nil)
      perform_enqueued_jobs(only: EmailDeliveryJob)

      expect(mail.subject).to eq('Priorität geändert: Regal wackelt')
      words_of(mail).each do |words|
        expect(words).to include('Dringlichkeit: niedrig → dringend', 'Regal wackelt')
        expect(words).not_to match(/hat die Priorität|Autorin/)
      end
    end

    # Without its field a project has no words for the values: the mail shows them as stored,
    # under the general name of the field.
    it 'tells the stored values once the project has no such field any more' do
      changed_and_waiting('priority', 'high')
      project.ticket_attribute_definitions.where(name: 'priority').delete_all
      perform_enqueued_jobs(only: EmailDeliveryJob)

      expect(words_of(mail)).to all(include('Priorität: low → high'))
    end

    # A row that names no values says that the priority changed, and makes no change up.
    [{}, { 'parameters' => nil }, { 'parameters' => 'low' }].each do |payload|
      it "names no values for a row with #{payload.empty? ? 'no parameters' : "the parameters #{payload['parameters'].inspect}"}" do
        changed_and_waiting('priority', 'high').update_columns(payload: payload)
        perform_enqueued_jobs(only: EmailDeliveryJob)

        words_of(mail).each do |words|
          expect(words).to include('Ada Autorin hat die Priorität des Tickets', 'Regal wackelt')
          expect(words).not_to match(/→|Dringlichkeit|ohne/)
        end
      end
    end
  end

  # A title and the labels of a field are text somebody typed. The HTML part shows them as
  # typed and runs none of it; the text part and the subject hold no entities.
  it 'shows a title and labels with special characters as they were typed, in both parts' do
    reader.update!(language_preference: 'de')
    ticket.update_columns(title: 'Regal & <b>Tür</b>')
    project.ticket_attribute_definitions.find_by!(name: 'priority')
           .update_columns(labels: { 'de' => 'Eile & <i>Not</i>' },
                           options: { 'allowed_values' => [{ 'value' => 'low', 'labels' => { 'de' => '<u>kaum</u>' } },
                                                           { 'value' => 'high', 'labels' => { 'de' => 'sehr & gleich' } }] })

    change('priority', 'high')

    expect(mail.subject).to eq('Priorität geändert: Regal & <b>Tür</b>')
    words_of(mail).each do |words|
      # Once in the sentence about the change, once in the line of the ticket.
      expect(words.scan('Regal & <b>Tür</b>').size).to eq(2)
      expect(words).to include('Eile & <i>Not</i>: <u>kaum</u> → sehr & gleich')
    end
  end

  describe 'what is mailed' do
    # One switch in the settings turns off the row in the list and its mail together.
    { 'priority' => %w[high on_priority_change], 'status' => %w[wip on_status_change] }.each do |field, (value, switch)|
      it "sends nothing about a changed #{field} to somebody who switched that off" do
        reader.notification_settings.update_ticket_switches(User::NotificationSettings::TICKET_SWITCHES.index_with { |name| name == switch ? '0' : '1' })

        change(field, value)

        expect(mails).to be_empty
        expect(Notification.where(recipient: reader)).not_to exist
      end
    end

    it 'sends nothing to the person who made the change' do
      NotificationSubscription.system_subscribe(user: writer, item: ticket)

      change('priority', 'high')

      expect(mails.flat_map(&:to)).to eq([reader.email])
    end

    # A generic edit is stored as the event `ticket_status_changed` as well. The list shows it
    # as a quiet row, and a mail about it would tell of a status nobody touched.
    it 'sends nothing about an edit that changed no status' do
      Current.set(user: writer) { ticket.update!(summary: 'Das Regal wackelt seit Montag.') }
      run_the_chain

      row = Notification.find_by!(recipient: reader, channel: 'email')
      expect(row).to have_attributes(event_type: 'ticket_status_changed', payload: include('action' => 'updated'))
      expect(mails).to be_empty
    end

    # A mail may be on its way when the next change comes. A change that joined the row of that
    # mail would be told by none.
    it 'tells two changes in a row in two mails, each with its own values' do
      reader.update!(language_preference: 'de')

      write('priority', 'high')
      write('priority', 'low')
      run_the_chain

      expect(mails.map { |mail| words_of(mail).last[/Dringlichkeit: \S+ → \S+/] })
        .to contain_exactly('Dringlichkeit: niedrig → dringend', 'Dringlichkeit: dringend → niedrig')
    end

    # Several fields of one ticket, changed in one go: each is an event of its own, as when they are
    # changed in the ticket's form. Only the field that was written last used to be told.
    it 'tells two fields changed in one go in two mails' do
      expect(Actors::ApplyTicketChanges.call(project: project, ticket_ids: [ticket.id], current_user: writer,
                                             changes: [{ 'field' => 'status', 'value' => 'wip' },
                                                       { 'field' => 'priority', 'value' => 'high' }])).to be_success
      run_the_chain

      expect(mails.map(&:subject)).to contain_exactly('Status geändert: Regal wackelt', 'Priorität geändert: Regal wackelt')
    end

    # A run over several tickets is one event of the project, with a mail of its own kind.
    it 'sends no mail per ticket when several tickets change at once' do
      change('priority', 'high', tickets: [ticket, another_ticket])

      expect(Notification.where(recipient: reader).pluck(:event_type).uniq).to eq(['tickets_bulk_changed'])
      expect(mails).to be_empty
    end

    # Two values of a field become one: every ticket with the value that goes is rewritten, each
    # with a row in the list. It is one edit of the project's fields, not a mail per ticket.
    it 'sends no mail per ticket when two values of a field are merged' do
      tickets = [ticket, another_ticket]
      field = project.ticket_attribute_definitions.find_by!(name: 'priority')

      expect(Actors::MergeTicketAttributeOption.call(attribute_definition: field, source_value: 'low', target_value: 'high',
                                                     current_user: writer)).to be_success
      run_the_chain

      rows = Notification.where(recipient: reader, event_type: 'ticket_blocker')
      expect(rows.pluck(:notifiable_id, :channel)).to match_array(tickets.map { |changed| [changed.id, 'in_app'] })
      expect(mails).to be_empty
    end
  end
end
