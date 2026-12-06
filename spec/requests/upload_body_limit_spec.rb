# frozen_string_literal: true

require 'rails_helper'

# What:  The regular upload doors (a ticket, a comment, a document and its versions) refuse a
#        body over Lalabase::UploadLimits::MAX_REQUEST_BYTES before anything parses it, and
#        answer a Turbo form with a flash, everything else with public/413.html.
# Type:  Request spec through the whole middleware stack, with a signed-in member who could
#        write each of these records. :ci_guard.
# Why:   Until then Rack wrote up to 128 file parts of a body of up to 10 GB to temporary
#        files before the first validator ran, and Active Storage copied every file onto the
#        disk of the database. One request of one member could fill it.
#
# A refused body is never read, so the examples claim its size (Content-Length) and carry a
# small one: what proves the refusal is the multipart parser that never ran and the rows
# that were never written. The control of each door is the same request with its true
# length, which writes. Where the boundary lies (one byte over and exactly at the limit):
# spec/lib/lalabase/upload_body_limit_spec.rb.
RSpec.describe 'Upload body limit', :ci_guard, type: :request do
  let(:limit) { Lalabase::UploadLimits::MAX_REQUEST_BYTES }
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:ticket) { create(:ticket, project: project, organisation: organisation, creator: user, title: 'Fall') }
  let(:post_record) { create(:post, ticket: ticket, organisation: organisation, user: user) }
  let(:document) { create(:document, project: project, organisation: organisation) }
  let(:turbo) { { 'Accept' => 'text/vnd.turbo-stream.html, text/html, application/xhtml+xml' } }
  let(:page) { { 'Accept' => 'text/html' } }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation))
    sign_in user
  end

  after { ActsAsTenant.current_tenant = nil }

  def upload
    fixture_file_upload('test_file.txt', 'text/plain')
  end

  # Counts every multipart body Rack parses; a refused one must not be among them.
  def watching_the_parser
    parsed = []
    allow(Rack::Multipart).to receive(:parse_multipart).and_wrap_original do |original, env, *rest|
      parsed << env['PATH_INFO']
      original.call(env, *rest)
    end
    yield parsed
  end

  # Paused for Prosopite: the same counts repeat once per door on purpose.
  def stored
    Prosopite.pause { stored_counts }
  end

  def stored_counts
    { tickets: Ticket.count, posts: Post.count, ticket_documents: TicketDocument.count,
      post_documents: PostDocument.count, document_versions: DocumentVersion.count, blobs: ActiveStorage::Blob.count }
  end

  # Each door with the request a form of it sends.
  def doors
    {
      'ticket create' => [:post, organisation_project_tickets_path(organisation, project),
                          { ticket: { title: 'Neu', ticket_document_files: [upload] } }],
      'ticket update' => [:patch, organisation_project_ticket_path(organisation, project, ticket),
                          { ticket: { title: 'Fall', ticket_document_files: [upload] } }],
      'comment create' => [:post, organisation_project_ticket_posts_path(organisation, project, ticket),
                           { post: { content: 'Hallo', post_document_files: [upload] } }],
      'comment update' => [:patch, organisation_project_ticket_post_path(organisation, project, ticket, post_record),
                           { post: { content: 'Hallo', post_document_files: [upload] } }],
      'document create' => [:post, organisation_project_documents_path(organisation, project),
                            { document: { document_versions_attributes: { '0' => { title: 'Plan', document_version_file: upload } } } }],
      'document version' => [:post, create_version_organisation_project_document_path(organisation, project, document),
                             { document_version: { title: 'Plan v2', document_version_file: upload } }],
      # After the version: the answer of an update draws the current version.
      'document update' => [:patch, organisation_project_document_path(organisation, project, document),
                            { document: { title: 'Plan' } }]
    }
  end

  it 'sits in front of Rack::MethodOverride, the first middleware that reads a form body' do
    stack = Rails.application.middleware.map(&:name)

    expect(stack.index('Lalabase::UploadBodyLimit')).to be < stack.index('Rack::MethodOverride')
  end

  it 'refuses a body one byte over the limit at every door before parsing it, and writes nothing' do
    watching_the_parser do |parsed|
      doors.each do |door, (verb, path, params)|
        before = stored
        send(verb, path, params: params, headers: page.merge('CONTENT_LENGTH' => (limit + 1).to_s))

        expect(response).to have_http_status(:content_too_large), door
        expect(stored).to eq(before), door
      end

      expect(parsed).to be_empty
    end
  end

  it 'lets the same requests through with their true length (the control)' do
    watching_the_parser do |parsed|
      Prosopite.pause do
        doors.each do |door, (verb, path, params)|
          send(verb, path, params: params, headers: turbo)

          expect(response).not_to have_http_status(:content_too_large), door
        end
      end

      expect(parsed.size).to eq(doors.size)
    end
    expect(TicketDocument.count).to eq(2)
    expect(PostDocument.count).to eq(2)
    expect(DocumentVersion.where(document: document).count).to eq(1)
  end

  it 'counts a form that updates with POST and _method=patch, as browsers send it' do
    watching_the_parser do |parsed|
      post organisation_project_ticket_path(organisation, project, ticket),
           params: { _method: 'patch', ticket: { title: 'Fall', ticket_document_files: [upload] } },
           headers: turbo.merge('CONTENT_LENGTH' => (limit + 1).to_s)

      expect(response).to have_http_status(:content_too_large)
      expect(parsed).to be_empty
    end
    expect(ticket.reload.ticket_documents).to be_empty
  end

  it 'counts a padded path, which Rails routes to the same action' do
    padded = organisation_project_tickets_path(organisation, project).sub('/tickets', '//tickets')

    expect { post padded, params: { ticket: { title: 'Neu' } }, headers: page.merge('CONTENT_LENGTH' => (limit + 1).to_s) }
      .not_to change(Ticket, :count)
    expect(response).to have_http_status(:content_too_large)
  end

  it 'answers a Turbo form with a flash that stays and names both limits in German and English' do
    post organisation_project_ticket_posts_path(organisation, project, ticket),
         params: { post: { content: 'Hallo', post_document_files: [upload] } },
         headers: turbo.merge('CONTENT_LENGTH' => (limit + 1).to_s)

    expect(response).to have_http_status(:content_too_large)
    expect(response.media_type).to eq('text/vnd.turbo-stream.html')
    stream = Nokogiri::HTML.fragment(response.body).at_css('turbo-stream')
    expect(stream['action']).to eq('prepend')
    expect(stream['target']).to eq('flash')
    flash = Nokogiri::HTML.fragment(stream.at_css('template').inner_html).at_css('[data-controller="neo-flash"]')
    expect(flash['data-neo-flash-auto-hide-value']).to eq('false')
    numbers = { file_mb: 50, request_mb: 116 }
    %i[de en].each do |locale|
      expect(flash.text).to include(I18n.t('services.file_uploads.refusals.body_too_large', locale: locale, **numbers))
    end
  end

  it 'answers everything else with the static page public/413.html' do
    post organisation_project_documents_path(organisation, project),
         params: { document: { document_versions_attributes: { '0' => { title: 'Plan', document_version_file: upload } } } },
         headers: page.merge('CONTENT_LENGTH' => (limit + 1).to_s)

    expect(response).to have_http_status(:content_too_large)
    expect(response.media_type).to eq('text/html')
    expect(response.body).to eq(File.read(Lalabase::ErrorPages.path('413')))
  end

  it 'writes one warning line and one event per refusal, with the numbers to calibrate the limit by' do
    events = []
    allow(Rails.logger).to receive(:warn).and_call_original
    path = organisation_project_tickets_path(organisation, project)

    ActiveSupport::Notifications.subscribed(->(*args) { events << args.last }, Lalabase::UploadLimits::EVENT) do
      post path, params: { ticket: { title: 'Neu' } }, headers: page.merge('CONTENT_LENGTH' => (limit + 1).to_s)
    end

    expect(events).to eq([{ layer: :body, reason: :body_too_large, limit: limit, declared: (limit + 1).to_s,
                            method: 'POST', path: path }])
    expect(Rails.logger).to have_received(:warn).with(
      "[UploadLimits] upload refused: layer=body reason=body_too_large limit=#{limit} declared=#{limit + 1} method=POST path=#{path}"
    ).once
  end
end
