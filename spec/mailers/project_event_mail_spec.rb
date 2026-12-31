# frozen_string_literal: true

require 'rails_helper'

# What:  the mail about an event of a project (a new note, a moved meeting, a new member):
#        who did what, in which project, in both parts, in German and in English.
# Why:   the event types behind these mails are coarse. A new meeting, a moved ticket and a
#        changed right are all stored as `project_announcement`, and each of these mails said
#        that somebody had published an announcement. The mail about a new note or file asked
#        for readers its records do not have, so it could not be drawn at all.
# How:   an event is written as the application writes it and goes through the outbox and the
#        fanout (spec/support/notification_mail_chain.rb). The example then hands the mail row
#        of the reader to EmailDeliveryJob itself: which rows leave at once is the rule of
#        spec/services/notifications/fanout_service_project_event_recipients_spec.rb. One
#        example goes the whole way.
RSpec.describe 'The mail about an event of a project', type: :mailer do
  include ProjectEventRows
  include_context 'with the chain of a notification mail'

  # What the events are about stands before the event: only the event itself is told.
  let!(:other_project) { create(:project, organisation: organisation, name: 'Lager') }
  let!(:ticket) { create(:ticket, project: project, organisation: organisation, creator: writer, title: 'Regal wackelt') }
  let!(:meeting) { create(:meeting, project: project, organisation: organisation, creator: writer, title: 'Jour fixe') }
  let!(:document) { titled_document(organisation, project, 'Angebot', creator: writer) }
  let!(:newcomer) { member('Mia', 'Neu') }

  # Each event as the application writes it.
  events = {
    'note_created' => -> { create(:note, project: project, organisation: organisation, creator: writer, title: 'Lieferschein') },
    'document_created' => -> { project.track_document_created(document) },
    'meeting_created' => -> { create(:meeting, project: project, organisation: organisation, creator: writer, title: 'Jour fixe') },
    'meeting_moved_in' => -> { project.track_meeting_moved_in(meeting, other_project) },
    'meeting_moved_out' => -> { project.track_meeting_moved_out(meeting, other_project) },
    'meeting_deleted' => -> { meeting.destroy! },
    'ticket_moved_in' => -> { project.track_ticket_moved_in(ticket, other_project) },
    'ticket_moved_out' => -> { project.track_ticket_moved_out(ticket, other_project) },
    'member_added' => -> { project.track_member_added(newcomer) },
    'member_removed' => -> { project.track_member_removed(newcomer) },
    'permission_changed' => -> { project.track_permission_changed(newcomer, 'tickets_access' => %w[read_only read_write]) },
    'updated' => -> { project.update!(description: 'Regale für das neue Lager') }
  }

  def written_by_writer(&)
    fan_out
    Notification.delete_all
    Current.set(user: writer, &)
    fan_out
  end

  # The mail of the event `action`, sent by the job that sends it.
  def mail_about(action)
    row = Notification.where(recipient: reader, channel: 'email').sole
    expect(row.payload['action']).to eq(action)
    yield row if block_given?
    EmailDeliveryJob.new.perform(row.id)
    mail
  end

  { 'de' => { 'note_created' => ['Neue Notiz: Lieferschein', 'Ada Autorin hat eine Notiz angelegt: Lieferschein'],
              'document_created' => ['Neue Datei: Angebot', 'Ada Autorin hat eine Datei hinzugefügt: Angebot'],
              'meeting_created' => ['Neues Meeting: Jour fixe', 'Ada Autorin hat ein Meeting angelegt: Jour fixe'],
              'meeting_moved_in' => ['Meeting verschoben: Jour fixe', 'Ada Autorin hat ein Meeting verschoben: Jour fixe'],
              'meeting_moved_out' => ['Meeting verschoben: Jour fixe', 'Ada Autorin hat ein Meeting verschoben: Jour fixe'],
              'meeting_deleted' => ['Meeting gelöscht: Jour fixe', 'Ada Autorin hat ein Meeting gelöscht: Jour fixe'],
              'ticket_moved_in' => ['Ticket verschoben: Regal wackelt', 'Ada Autorin hat das Ticket verschoben: Regal wackelt'],
              'ticket_moved_out' => ['Ticket verschoben: Regal wackelt', 'Ada Autorin hat das Ticket verschoben: Regal wackelt'],
              'member_added' => ['Neues Mitglied: Regalbau', 'Ada Autorin hat ein Mitglied hinzugefügt'],
              'member_removed' => ['Mitglied entfernt: Regalbau', 'Ada Autorin hat ein Mitglied entfernt'],
              'permission_changed' => ['Rechte geändert: Regalbau', 'Ada Autorin hat Rechte geändert'],
              'updated' => ['Projekt geändert: Regalbau', 'Ada Autorin hat das Projekt geändert'] },
    'en' => { 'note_created' => ['New note: Lieferschein', 'Ada Autorin created a note: Lieferschein'],
              'document_created' => ['New file: Angebot', 'Ada Autorin added a file: Angebot'],
              'meeting_created' => ['New meeting: Jour fixe', 'Ada Autorin created a meeting: Jour fixe'],
              'meeting_moved_in' => ['Meeting moved: Jour fixe', 'Ada Autorin moved a meeting: Jour fixe'],
              'meeting_moved_out' => ['Meeting moved: Jour fixe', 'Ada Autorin moved a meeting: Jour fixe'],
              'meeting_deleted' => ['Meeting deleted: Jour fixe', 'Ada Autorin deleted a meeting: Jour fixe'],
              'ticket_moved_in' => ['Ticket moved: Regal wackelt', 'Ada Autorin moved the ticket: Regal wackelt'],
              'ticket_moved_out' => ['Ticket moved: Regal wackelt', 'Ada Autorin moved the ticket: Regal wackelt'],
              'member_added' => ['New member: Regalbau', 'Ada Autorin added a member'],
              'member_removed' => ['Member removed: Regalbau', 'Ada Autorin removed a member'],
              'permission_changed' => ['Permissions changed: Regalbau', 'Ada Autorin changed permissions'],
              'updated' => ['Project changed: Regalbau', 'Ada Autorin changed the project'] } }.each do |language, mails|
    mails.each do |action, (subject, sentence)|
      it "says in #{language} what happened for #{action}" do
        reader.update!(language_preference: language)

        written_by_writer { instance_exec(&events.fetch(action)) }
        mail = mail_about(action)

        expect(mail.to).to eq([reader.email])
        expect(mail.subject).to eq(subject)
        words_of(mail).each do |words|
          expect(words).to include(sentence, 'Regalbau')
          # A member an event is about is named in Lalabase, not in a mail.
          expect(words).not_to match(/translation missing|Ankündigung|announcement|Mia/i)
        end
      end
    end
  end

  it 'has an example for every event the list has words for' do
    expect(events.keys).to match_array(Inbox::LaneKind::WORDED_CARDS + Inbox::ActivityLine::PROJECT_TICKET_ACTIONS.keys - ['ticket_created'])
  end

  # A new project is told to everybody who may read it. The list has no words of its own for
  # that event, and the mail makes none up.
  { 'de' => 'Neues im Projekt: Neubau', 'en' => 'News in the project: Neubau' }.each do |language, subject|
    it "keeps to a plain heading in #{language} for an event without words of its own" do
      reader.update!(language_preference: language)

      written_by_writer { create(:project, organisation: organisation, name: 'Neubau') }
      mail = mail_about('created')

      expect(mail.subject).to eq(subject)
      words_of(mail).each do |words|
        expect(words).to include(subject.split(':').first, 'Neubau')
        expect(words).not_to match(/translation missing|Ankündigung|announcement/i)
      end
    end
  end

  it 'names the event alone once the account behind it is gone' do
    reader.update!(language_preference: 'de')

    written_by_writer { instance_exec(&events.fetch('note_created')) }
    mail = mail_about('note_created') { |row| row.update_columns(actor_id: nil) }

    expect(mail.subject).to eq('Neue Notiz: Lieferschein')
    expect(words_of(mail)).to all(include('Neue Notiz: Lieferschein'))
    expect(words_of(mail).join).not_to match(/hat eine Notiz angelegt|Autorin/)
  end

  # The words of the organisation in front of every subject, also of one that is no title.
  it 'opens the subject with the prefix of the organisation' do
    reader.update!(language_preference: 'de')
    organisation.update!(email_subject_prefix: 'Nord')

    written_by_writer { instance_exec(&events.fetch('note_created')) }

    expect(mail_about('note_created').subject).to eq('[Nord] Neue Notiz: Lieferschein')
  end

  # Names somebody typed: the HTML part shows them as typed and runs none of it, the text
  # part and the subject hold no entities.
  it 'shows names with special characters as they were typed, in both parts' do
    reader.update!(language_preference: 'de')
    project.update_columns(name: 'Regal & <i>Bau</i>')

    written_by_writer { create(:note, project: project, organisation: organisation, creator: writer, title: 'Schein & <b>Lieferung</b>') }
    mail = mail_about('note_created')

    expect(mail.subject).to eq('Neue Notiz: Schein & <b>Lieferung</b>')
    words_of(mail).each do |words|
      expect(words).to include('hat eine Notiz angelegt: Schein & <b>Lieferung</b>', 'Projekt: Regal & <i>Bau</i>')
    end
  end

  it 'leads to the notification, which opens the project, from both parts' do
    written_by_writer { instance_exec(&events.fetch('note_created')) }
    row = nil
    mail = mail_about('note_created') { |found| row = found }

    address = button_address(mail)
    expect(address).to eq("http://www.example.com#{open_organisation_notification_path(organisation, row, source: 'email')}")
    expect(mail.text_part.decoded).to include(address)
  end

  # The mail names the note, so it is for whoever may read notes. The job asks that again
  # before it sends, by the area of the event (Notification.accessible_for).
  it 'is not sent to somebody who may no longer read what it names' do
    colleague = create(:user)
    create(:membership, user: colleague, organisation: organisation, role: create(:role, organisation: organisation))
    right = create(:project_permission, user: colleague, project: project, notes_access: 'read_only', documents_access: 'read_only')
    written_by_writer { instance_exec(&events.fetch('note_created')) }
    row = Notification.where(recipient: colleague, channel: 'email').sole

    { 'no_access' => 0, 'read_only' => 1 }.each do |access, sent|
      right.update!(notes_access: access)
      Current.reset
      EmailDeliveryJob.new.perform(row.id)

      expect(mails.size).to eq(sent), "with notes: #{access}"
    end
    expect(mail.to).to eq([colleague.email])
  end

  # Somebody who follows a project and works in it reaches the score a mail needs.
  it 'reaches a follower who works in the project, from the write to the delivery' do
    reader.update!(language_preference: 'de')
    NotificationSubscription.create!(user: reader, subscribable: project, mode: 'follow')
    create(:activity, organisation: organisation, trackable: project, actor: reader, action: 'updated',
                      key: 'project.updated', skip_notifications: true)

    written_by_writer { instance_exec(&events.fetch('meeting_created')) }
    perform_enqueued_jobs(only: EmailDeliveryJob)

    expect(mail.to).to eq([reader.email])
    expect(mail.subject).to eq('Neues Meeting: Jour fixe')
  end
end
