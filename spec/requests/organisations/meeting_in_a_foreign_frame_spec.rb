# frozen_string_literal: true

require 'rails_helper'

# What: the meeting's display drawn in a frame that is not its own, turbo-frame#ticket_display_frame
#       of the activity page of a project and of the lane of both inboxes (Inbox::ObjectFrame).
# Why:  the audit of S4c found two things that break there, each red here first.
#       1. The refresh link under a summary that is being written names the meeting's home
#          frame and no frame_id. Turbo falls back to the frame the link stands in and asks
#          with its id in the Turbo-Frame header; the controller answered for its home frame,
#          and the lane showed "Content missing" (on the activity page as well). The same
#          link is drawn by the summary's broadcast, which knows no frame at all. The
#          controller now answers into the frame that asked (AnsweringFrame), from a closed
#          list, so nothing else changes on the meeting's own page.
#       2. On /inbox both AI sections said "the assistant is not enabled for you" to a writer
#          whose gate is open: assistant_available? is false there only because the page
#          above the organisations has no assistant panel. The sentence now asks the gate.
RSpec.describe 'A meeting in a frame that is not its own', :ci_guard, type: :request do
  before { Prosopite.pause }
  after { Prosopite.resume }

  let(:organisation) do
    create(:organisation, name: 'Nord GmbH', assistant_enabled: true, ai_enabled: true,
                          ai_provider: 'openai', ai_access_token: 'sk-org-own-1234567890abcdef')
  end
  let(:user) { create(:user, first_name: 'Lea', last_name: 'Leser') }
  let(:role) { create(:admin_role, organisation: organisation) }
  let(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation, name: 'Portal') } }
  let(:meeting) do
    ActsAsTenant.with_tenant(organisation) do
      create(:meeting, organisation: organisation, project: project, creator: user, title: 'Kickoff Portal', notes: 'Start im Mai')
    end
  end

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: role, active: true)
    end
    sign_in user
  end

  def html = Nokogiri::HTML(response.body)

  def show(headers: {}, **query)
    get organisation_project_meeting_path(organisation, project, meeting, frame: 'content', **query), headers: headers
    expect(response).to have_http_status(:ok)
    html
  end

  describe 'the frame the display answers into' do
    it 'answers the frame of a lane that asked by its header alone, as the refresh link of a summary asks' do
      answer = show(headers: { 'Turbo-Frame' => 'ticket_display_frame' })

      expect(answer.at_css('turbo-frame#ticket_display_frame #meeting-header')).to be_present
      expect(answer.at_css('turbo-frame#meeting_display_frame')).to be_nil
    end

    it 'keeps answering its home frame on the meeting page, by header or by address' do
      expect(show(headers: { 'Turbo-Frame' => 'meeting_display_frame' }).at_css('turbo-frame#meeting_display_frame #meeting-header'))
        .to be_present
      expect(show(headers: { 'Turbo-Frame' => 'meeting_display_frame' }, frame_id: 'meeting_display_frame')
               .at_css('turbo-frame#meeting_display_frame')).to be_present
    end

    it 'lets the address win over the header, as the edit form of a lane names its frame' do
      answer = show(headers: { 'Turbo-Frame' => 'meeting_display_frame' }, frame_id: 'ticket_display_frame')

      expect(answer.at_css('turbo-frame#ticket_display_frame')).to be_present
      expect(answer.at_css('turbo-frame#meeting_display_frame')).to be_nil
    end

    # A section of the meeting refreshes itself through the detail and asks with the home
    # frame (meeting-section-sync); its own frame, asked by a link inside it, gets the home
    # frame back too, and Turbo cuts the section out of it by its id.
    it 'answers its home frame to a frame id it does not know, from the header or the address' do
      expect(show(headers: { 'Turbo-Frame' => "ticket_suggestions_meeting_#{meeting.id}" })
               .at_css('turbo-frame#meeting_display_frame')).to be_present
      answer = show(headers: { 'Turbo-Frame' => 'ticket_display_frame' }, frame_id: 'somebody_elses_frame')

      expect(answer.at_css('turbo-frame#ticket_display_frame')).to be_present
      expect(response.body).not_to include('somebody_elses_frame')
      show(headers: { 'Turbo-Frame' => 'meeting_display_frame' }, frame_id: '"><script>x</script>')
      expect(html.at_css('turbo-frame#meeting_display_frame')).to be_present
    end

    # "Alle Meetings" asks for the form of a new meeting into the frame below its project
    # select (MeetingsOverviewController::NEW_FORM_FRAME_ID), by address.
    it 'answers the form of a new meeting into the frame of "Alle Meetings" that names itself' do
      get new_organisation_project_meeting_path(organisation, project, frame: 'content', frame_id: 'meeting_new_form'),
          headers: { 'Turbo-Frame' => 'meeting_new_form' }

      expect(response).to have_http_status(:ok)
      expect(html.at_css('turbo-frame#meeting_new_form')).to be_present
    end

    it 'draws its own edit link and form for the frame it stands in' do
      answer = show(headers: { 'Turbo-Frame' => 'ticket_display_frame' })
      edit = answer.at_css("a[title='#{I18n.t('views.organisations.meetings.show.edit_meeting')}']")

      expect(edit['data-turbo-frame']).to eq('ticket_display_frame')
      expect(Rack::Utils.parse_query(URI(edit['href']).query)).to include('frame_id' => 'ticket_display_frame')
    end
  end

  describe 'the refresh link of a summary being written' do
    before { ActsAsTenant.with_tenant(organisation) { meeting.update!(summary_creation_flag: true) } }

    def refresh_link(answer)
      answer.css('a').find { |a| a.text.squish == I18n.t('views.organisations.meetings.show.summary_refresh') }
    end

    # The link from the page itself and from the summary's broadcast: both ask without a
    # frame_id, so what Turbo sends from inside a lane is the frame's id in the header.
    it 'loads the meeting into the lane it was clicked in' do
      link = refresh_link(show(headers: { 'Turbo-Frame' => 'ticket_display_frame' }))
      expect(link).to be_present
      expect(Rack::Utils.parse_query(URI(link['href']).query)).not_to have_key('frame_id')

      get link['href'], headers: { 'Turbo-Frame' => 'ticket_display_frame' }

      expect(response).to have_http_status(:ok)
      expect(html.at_css('turbo-frame#ticket_display_frame #meeting-header')).to be_present
    end

    it 'loads the meeting into its home frame on the meeting page' do
      get organisation_project_meetings_path(organisation, project, meeting_id: meeting.id)
      link = refresh_link(html)
      expect(link['data-turbo-frame']).to eq('meeting_display_frame')

      get link['href'], headers: { 'Turbo-Frame' => 'meeting_display_frame' }

      expect(html.at_css('turbo-frame#meeting_display_frame #meeting-header')).to be_present
    end
  end

  describe 'the sentence about the assistant in the two AI sections' do
    let(:analyses) { 'views.organisations.meetings.analyses.assistant_not_enabled' }
    let(:suggestions) { 'views.organisations.meetings.ticket_suggestions.assistant_not_enabled' }

    def frame_from(referer)
      show(headers: { 'Turbo-Frame' => 'ticket_display_frame', 'Referer' => "http://www.example.com#{referer}" })
    end

    def sentences(answer)
      [analyses, suggestions].select { |key| answer.text.include?(I18n.t(key)) }
    end

    context 'for a writer whose gate is open' do
      before do
        ActsAsTenant.with_tenant(organisation) do
          create(:permission, role: role, category: 'assistant', action: 'use_assistant', allowed: true)
        end
      end

      it 'says nothing about enabling on /inbox, where only the panel is missing' do
        answer = frame_from(all_inboxes_path)

        expect(answer.at_css('#meeting-header')).to be_present
        expect(sentences(answer)).to eq([])
        # The page above has no panel: no entry to the assistant either (S3, the referrer rule).
        expect(answer.at_css('[data-assistant-trigger-intent-value]')).to be_nil
      end

      it 'offers the assistant in the lane of the organisation, and says nothing about enabling' do
        answer = frame_from(organisation_notifications_path(organisation))

        expect(sentences(answer)).to eq([])
        expect(answer.at_css('[data-assistant-trigger-intent-value="analysis"]')).to be_present
      end
    end

    context 'for a writer whose gate is shut' do
      before { organisation.update!(assistant_enabled: false) }

      it 'says it in both sections on /inbox and on the meeting page' do
        expect(sentences(frame_from(all_inboxes_path))).to eq([analyses, suggestions])

        get organisation_project_meetings_path(organisation, project, meeting_id: meeting.id)
        expect(sentences(html)).to eq([analyses, suggestions])
      end

      # The sentence tells where creation went in an organisation that has AI. Without AI
      # there is nothing to enable: both sections are drawn and neither says it.
      it 'says it in neither section where the organisation has no AI' do
        organisation.update!(ai_enabled: false)

        answer = frame_from(all_inboxes_path)

        expect(answer.at_css("turbo-frame#analyses_meeting_#{meeting.id}")).to be_present
        expect(answer.at_css("turbo-frame#ticket_suggestions_meeting_#{meeting.id}")).to be_present
        expect(sentences(answer)).to eq([])
      end
    end
  end
end
