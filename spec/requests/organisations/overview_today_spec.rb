# frozen_string_literal: true

require 'rails_helper'

# The overview widget "Heute" (Overview::Today, Overview::TodayComponent), on the page: which
# groups it draws and in which order, and what it never shows. A ticket of a project the reader may
# not open, a notification, and the title of a conversation never reach it.
RSpec.describe 'Overview widget "Heute"', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:reader) { create(:user) }
  let(:colleague) { create(:user) }
  let(:project) { new_project('Projekt Alpha') }
  let(:closed_project) { new_project('Projekt Geschlossen') }

  before do
    ActsAsTenant.current_tenant = organisation
    Prosopite.pause do
      make_token_owner_a_member(reader, organisation, projects: [project])
      make_token_owner_a_member(colleague, organisation, projects: [project, closed_project])
    end
  end

  after { ActsAsTenant.current_tenant = nil }

  def new_project(name)
    ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation, name: name) }
  end

  def ticket(title, assignee: reader, due_date: nil, priority: nil, status: nil, in_project: project)
    Prosopite.pause do
      created = create(:ticket, project: in_project, organisation: organisation, creator: colleague, title: title)
      created.assignees << assignee if assignee
      attributes = created.custom_attributes.merge('due_date' => due_date&.iso8601, 'priority' => priority).compact
      attributes['status'] = status if status
      created.update_columns(custom_attributes: attributes)
      created
    end
  end

  def today_widget
    sign_in reader
    get organisation_root_path(organisation)
    expect(response).to have_http_status(:ok)

    heading = Nokogiri::HTML(response.body).css('h2').find { |node| node.text.strip == I18n.t('overview.widgets.today') }
    raise 'no widget "Heute" on the page' unless heading

    heading.parent.parent
  end

  def group_names(widget)
    widget.css('section').map { |section| section['aria-label'] }
  end

  def label(key)
    I18n.t("overview.today.group_#{key}")
  end

  it 'draws only the groups that hold a row, from the most urgent on, each ticket once' do
    ticket('Gestern faellig', due_date: Date.current - 1, priority: 'Hoch')
    ticket('Heute faellig', due_date: Date.current)
    ticket('Wichtig ohne Termin', priority: 'Hoch')
    ticket('Irgendwann')

    widget = today_widget

    expect(group_names(widget)).to eq([label('overdue'), label('due_today'), label('high_priority')])
    text = widget.text.squish
    # High priority AND overdue: only under "overdue".
    expect(text.scan('Gestern faellig').size).to eq(1)
    expect(text).to include("#{label('overdue')} (1)", "#{label('high_priority')} (1)")
    # Not due, not urgent: it waits for the other tickets of the organisation, not here.
    expect(text).not_to include('Irgendwann')
  end

  it 'puts a ticket that waits at the end of its group, with the hourglass of the ticket list' do
    waiting = ticket('Wartet auf Zulieferung', due_date: Date.current - 3)
    ticket('Kann sofort los', due_date: Date.current - 1)
    Prosopite.pause do
      blocker = ticket('Zulieferung', assignee: colleague)
      TicketRelation.create!(source_ticket: blocker, target_ticket: waiting, relation_type: :blocks)
    end

    rows = today_widget.css('section').first.css('li')

    expect(rows.map { |row| row.text.squish }).to match([a_string_including('Kann sofort los'),
                                                         a_string_including('Wartet auf Zulieferung')])
    expect(rows.last.css('.ticket-waiting-mark')).to be_present
    expect(rows.first.css('.ticket-waiting-mark')).to be_empty
  end

  it 'shows a past-due ticket even when its status closes tickets in another project' do
    other = new_project('Projekt Beta')
    make_token_owner_a_member(reader, organisation, projects: [other])
    option = { 'value' => 'review', 'system_functions' => ['is_closed'] }
    create(:ticket_attribute_definition, :select, project: other, name: 'status', options: { 'allowed_values' => [option] })
    ticket('Ohne Termin', in_project: other)
    ticket('Abgeschlossen', due_date: Date.yesterday, status: 'review', in_project: other)
    ticket('Zur Prüfung', due_date: Date.yesterday, status: 'review')

    widget = today_widget
    expect(group_names(widget)).to eq([label('overdue')])
    expect(widget.css('section li').map { |row| row.text.squish }).to match([a_string_including('Zur Prüfung')])
  end

  it 'reads no ticket of a project the reader may not open, even one assigned to them' do
    ticket('Im geschlossenen Projekt', due_date: Date.current - 1, in_project: closed_project)
    ticket('Im offenen Projekt', due_date: Date.current - 1)

    text = today_widget.text

    expect(text).to include('Im offenen Projekt')
    expect(text).not_to include('Im geschlossenen Projekt', 'Projekt Geschlossen')
  end

  # What is unread has its places: "Mitteilungen" and "Nachrichten", each with its count.
  # A mention is a row no code writes; one that stands in the table all the same has no group here.
  it 'holds no unread row, neither a notification nor a message nor a mention' do
    Prosopite.pause do
      create(:notification, recipient: reader, actor: colleague, organisation: organisation, project: project,
                            notifiable: project, channel: 'in_app', event_type: 'mention', state: 'queued')
      create(:notification, recipient: reader, actor: colleague, organisation: organisation, project: project,
                            notifiable: project, channel: 'in_app', event_type: 'project_announcement', state: 'queued')
      unread_conversation_rows(organisation: organisation, recipient: reader, author: colleague)
    end
    expect(reader.unread_notifications_count(organisation)).to eq(3)

    expect(today_widget.text.squish).to eq("#{I18n.t('overview.widgets.today')} #{I18n.t('overview.today.empty')}")
    expect(Nokogiri::HTML(response.body).at_css('turbo-frame#overview').text).not_to include(I18n.t('notifications.titles.mention'))
  end

  describe 'meetings with open ticket suggestions' do
    def meeting(title, creator: reader, occurred_at: 2.days.ago, suggestions: [:open], in_project: project)
      Prosopite.pause do
        created = create(:meeting, organisation: organisation, project: in_project, creator: creator,
                                   title: title, occurred_at: occurred_at)
        suggestions.each { |status| create(:meeting_ticket_suggestion, meeting: created, status: status) }
        created
      end
    end

    def write_meetings(user, in_project)
      Prosopite.pause { ProjectPermission.find_by!(user: user, project: in_project).update!(meetings_access: 'read_write') }
    end

    before { write_meetings(reader, project) }

    it 'lists the recent meetings of mine that still hold open suggestions, one row each with the number' do
      mine = meeting('Kickoff Kunde', suggestions: %i[open open dismissed])
      joined = meeting('Planung mit Ben', creator: colleague)
      Prosopite.pause { create(:meeting_participant, meeting: joined, user: reader, display_name: 'Ich') }
      meeting('Nur Kollegen', creator: colleague)
      meeting('Alles entschieden', suggestions: %i[accepted dismissed])
      meeting('Vor drei Wochen', occurred_at: 21.days.ago)

      section = today_widget.css('section').find { |node| node['aria-label'] == label('meetings') }

      rows = section.css('li').map { |row| row.text.squish }
      expect(rows).to contain_exactly(a_string_including('Kickoff Kunde', I18n.t('overview.today.open_suggestions', count: 2)),
                                      a_string_including('Planung mit Ben', I18n.t('overview.today.open_suggestions', count: 1)))
      expect(section.css('a').map { |link| link['href'] })
        .to include(organisation_project_meeting_path(organisation, project, mine))
    end

    # Meeting.own_by: a participant linked to my own row of the people list is me; one linked
    # to a colleague's row or to a contact is not.
    it 'counts a meeting I take part in through my own row of the people list, never through another row' do
      rows = Prosopite.pause do
        { own: create(:person, organisation: organisation, name: 'Ich', user: reader),
          theirs: create(:person, organisation: organisation, name: 'Kollegin', user: colleague),
          contact: create(:person, organisation: organisation, name: 'Kundin') }
      end
      { own: 'Über meine Zeile', theirs: 'Über ihre Zeile', contact: 'Über eine Kundin' }.each do |key, title|
        held = meeting(title, creator: colleague)
        Prosopite.pause { create(:meeting_participant, meeting: held, person: rows[key], display_name: rows[key].name) }
      end

      section = today_widget.css('section').find { |node| node['aria-label'] == label('meetings') }

      expect(section.css('li').map { |row| row.text.squish }).to contain_exactly(a_string_including('Über meine Zeile'))
    end

    # A suggestion created after the SELECT belongs to the next view of the widget.
    it 'draws the meetings it counted when another one gains open suggestions meanwhile' do
      meeting('Kickoff Kunde')
      late = meeting('Gerade analysiert', suggestions: [])
      injected = false
      inject = lambda do |*, payload|
        next if injected || !payload[:sql].match?(/COUNT\(\*\).*meeting_ticket_suggestions/m)

        injected = true
        Prosopite.pause { create(:meeting_ticket_suggestion, meeting: late, status: :open) }
      end

      widget = ActiveSupport::Notifications.subscribed(inject, 'sql.active_record') { today_widget }

      expect(injected).to be(true)
      section = widget.css('section').find { |node| node['aria-label'] == label('meetings') }
      expect(section.css('li').map { |row| row.text.squish })
        .to contain_exactly(a_string_including('Kickoff Kunde', I18n.t('overview.today.open_suggestions', count: 1)))
    end

    # A layout of this widget alone: other widgets of the default (Seit dem letzten Besuch) read
    # meetings too, and the question is the statements of this one.
    it 'reads meeting fields and suggestion counts together in the scoped query, without the meeting texts' do
      Prosopite.pause do
        create(:overview_configuration, user: reader, organisation: organisation,
                                        layout: [{ 'widgets' => [{ 'key' => 'today' }] }])
      end
      meeting('Kickoff Kunde')
      statements = []
      collect = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/FROM "meetings"/) }

      ActiveSupport::Notifications.subscribed(collect, 'sql.active_record') { today_widget }

      expect(statements.size).to eq(1)
      expect(statements.first).to include('meeting_ticket_suggestions', '"meetings"."project_id"', 'COUNT(*)')
      expect(statements.first).not_to include('DISTINCT', '"meetings".*')
    end

    it 'counts every eligible meeting before limiting the rows to the most recent five' do
      6.times { |index| meeting("Planung #{index}", occurred_at: index.days.ago) }
      meeting('Private Planung', in_project: closed_project)

      section = today_widget.css('section').find { |node| node['aria-label'] == label('meetings') }

      expect(section.text.squish).to include("#{label('meetings')} (6)")
      expect(section.css('li').map { |row| row.text[/Planung \d+/] }).to eq((0..4).map { |index| "Planung #{index}" })
      expect(section.text).not_to include('Private Planung', closed_project.name)
    end

    it 'leaves out a meeting in a project where the reader may not write meetings' do
      Prosopite.pause { ProjectPermission.find_by!(user: reader, project: project).update!(meetings_access: 'read_only') }
      meeting('Nur lesbar')

      expect(group_names(today_widget)).not_to include(label('meetings'))
    end
  end

  describe 'my to-dos' do
    def todo(title, user: reader, done: false)
      Prosopite.pause do
        create(:personal_task, organisation: organisation, user: user, title: title,
                               completed_at: (Time.current if done))
      end
    end

    it 'lists my open to-dos and nobody else\'s' do
      todo('Angebot schreiben')
      todo('Schon erledigt', done: true)
      todo('Gehoert Kollegin', user: colleague)

      section = today_widget.css('section').find { |node| node['aria-label'] == label('todos') }

      expect(section.css('li').map { |row| row.text.squish }).to eq(['Angebot schreiben'])
    end

    it 'ticks a to-do with the notepad\'s own request, whose answer redraws the row here' do
      task = todo('Angebot schreiben')
      row_id = "overview_today_personal_task_#{task.id}"
      expect(today_widget.css("##{row_id} form").first['action'])
        .to eq(organisation_personal_task_path(organisation, task))

      patch organisation_personal_task_path(organisation, task), params: { toggle_completed: 1 },
                                                                 headers: { 'Accept' => 'text/vnd.turbo-stream.html' }

      expect(task.reload).to be_completed
      stream = Nokogiri::HTML(response.body).css("turbo-stream[action='replace'][target='#{row_id}']")
      expect(stream).to be_present
      expect(stream.first.inner_html).to include('line-through')
    end
  end

  it 'fills a quiet list with the other open tickets of the organisation, not a busy one' do
    ticket('Von jemand anderem', assignee: colleague)
    ticket('Im geschlossenen Projekt', assignee: colleague, in_project: closed_project)

    widget = today_widget
    expect(group_names(widget)).to eq([label('other_open')])
    expect(widget.text).to include('Von jemand anderem')
    expect(widget.text).not_to include('Im geschlossenen Projekt')

    (Overview::Today::OTHER_OPEN_BELOW - 1).times { |i| ticket("Mein Termin #{i}", due_date: Date.current - 1) }
    expect(group_names(today_widget)).to eq([label('overdue'), label('other_open')])

    ticket('Mein letzter Termin', due_date: Date.current - 1)
    expect(group_names(today_widget)).to eq([label('overdue')])
  end

  it 'draws the groups that are no tickets of mine behind them: meetings, to-dos, then what others have' do
    Prosopite.pause do
      ProjectPermission.find_by!(user: reader, project: project).update!(meetings_access: 'read_write')
      meeting = create(:meeting, organisation: organisation, project: project, creator: reader, occurred_at: 1.day.ago)
      create(:meeting_ticket_suggestion, meeting: meeting, status: :open)
      create(:personal_task, organisation: organisation, user: reader, title: 'Angebot schreiben')
    end
    ticket('Von jemand anderem', assignee: colleague)
    ticket('Heute faellig', due_date: Date.current)

    expect(group_names(today_widget)).to eq(%w[due_today meetings todos other_open].map { |key| label(key) })
  end

  describe 'the sentence above the rows' do
    def sentence
      today_widget
      sentence_beside_widget
    end

    # On the page today_widget fetched last.
    def sentence_beside_widget
      Nokogiri::HTML(response.body).at_css('p[data-overview-sentence]').text.squish
    end

    it 'tells the numbers of the widget, and nothing the widget leaves out' do
      ticket('Gestern faellig', due_date: Date.current - 1)
      ticket('Vorgestern faellig', due_date: Date.current - 2)
      ticket('Heute faellig', due_date: Date.current)
      ticket('Im geschlossenen Projekt', due_date: Date.current - 1, in_project: closed_project)

      expect(today_widget.text.squish).to include("#{label('overdue')} (2)")
      expect(sentence_beside_widget).to include(I18n.t('overview.sentence.overdue', count: 2))
    end

    it 'reads them from the same Overview::Today as the widget, once per request' do
      allow(Overview::Today).to receive(:new).and_call_original
      ticket('Gestern faellig', due_date: Date.current - 1)

      sentence

      expect(Overview::Today).to have_received(:new).once
    end

    it 'shares that one Overview::Today with a widget that shows more rows than the default' do
      Prosopite.pause do
        create(:overview_configuration, user: reader, organisation: organisation,
                                        layout: [{ 'widgets' => [{ 'key' => 'today', 'limit' => 10 }] }])
      end
      allow(Overview::Today).to receive(:new).and_call_original
      ticket('Gestern faellig', due_date: Date.current - 1)

      sentence

      expect(Overview::Today).to have_received(:new).once
    end

    # A ticket of mine without a due date and of no high priority is in no group. Until 2027-01-01 the
    # widget then said "no open tickets", below the sentence that counts that very ticket.
    { 'de' => ['Nichts drängt. 1 offenes Ticket bei dir.',
               'Heute Nichts steht an. Kein Ticket ist fällig und kein To-do offen.'],
      'en' => ['Nothing is pressing. 1 open ticket assigned to you.',
               'Today Nothing is waiting. No ticket is due and no to-do is open.'] }.each do |language, (calm, empty)|
      it "says that nothing presses, and the widget does not deny the ticket it counts (#{language})" do
        reader.update!(language_preference: language)
        ticket('Irgendwann')

        widget = I18n.with_locale(language) { today_widget }

        expect(widget.text.squish).to eq(empty)
        expect(sentence_beside_widget).to end_with(calm)
      end
    end
  end
end
