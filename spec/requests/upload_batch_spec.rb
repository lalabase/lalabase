# frozen_string_literal: true

require 'rails_helper'

# What:  A ticket, a comment and a document refuse the files of a request as a whole,
#        before anything is written: one file more than Lalabase::UploadLimits allows
#        for its kind, or one file over the file limit, and nothing is stored (no record,
#        no file row, no blob), every temporary file of the request is gone, and the
#        person reads why, in the answer their form expects.
# Type:  Request spec through the whole stack, a signed-in member who could write each
#        record. :ci_guard. The rule itself: spec/services/file_uploads/batch_spec.rb.
# Why:   Until then a ticket took any number of files and stored them after its own
#        commit, so a file refused there left a saved ticket that the person created a
#        second time. A comment dropped a refused file without a word and kept the rest,
#        and its own failure after the post was written committed the post.
RSpec.describe 'Files of one request', :ci_guard, type: :request do
  let(:max) { Lalabase::UploadLimits::MAX_FILES_PER_REQUEST }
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

  def uploads(count, bytes: 1)
    Array.new(count) do |index|
      Rack::Test::UploadedFile.new(StringIO.new('x' * bytes), 'text/plain', original_filename: "teil-#{index + 1}.txt")
    end
  end

  # Paused for Prosopite where several files are stored: Active Storage runs its callbacks
  # once per file (the attachment, the touch of its record), bounded by
  # Lalabase::UploadLimits::MAX_FILES_PER_REQUEST.
  def per_file(&) = Prosopite.pause(&)

  def stored
    Prosopite.pause do
      { tickets: Ticket.count, posts: Post.count, ticket_documents: TicketDocument.count,
        post_documents: PostDocument.count, document_versions: DocumentVersion.count, blobs: ActiveStorage::Blob.count }
    end
  end

  # The temporary files Rack writes for the file parts of a body; after the answer every
  # one of them is gone (Rack::TempfileReaper), refused or not.
  def watching_temporary_files
    written = []
    allow(Tempfile).to receive(:new).and_wrap_original do |original, *args, **options|
      original.call(*args, **options).tap { |file| written << file if Array(args.first).first == 'RackMultipart' }
    end
    yield written
  end

  def refusals(&)
    events = []
    ActiveSupport::Notifications.subscribed(->(*args) { events << args.last }, Lalabase::UploadLimits::EVENT, &)
    events
  end

  def too_many(count)
    I18n.t('services.file_uploads.refusals.too_many_files', count: count, chosen: count + 1, locale: :de)
  end

  describe 'a ticket' do
    it 'refuses one file more than allowed: no ticket, no file, no temporary file, the reason in the surface' do
      before = stored

      watching_temporary_files do |written|
        events = refusals do
          post organisation_project_tickets_path(organisation, project),
               params: { ticket: { title: 'Neu', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo
        end

        expect(written.size).to eq(max[:ticket] + 1)
        expect(written.map(&:path)).to all(be_nil)
        expect(events.map { |event| event.slice(:layer, :reason) }).to eq([{ layer: :batch, reason: :too_many_files }])
      end
      expect(stored).to eq(before)
      expect(response.media_type).to eq('text/vnd.turbo-stream.html')
      expect(response.body).to include('target="writing_surface"', CGI.escapeHTML(too_many(max[:ticket])), 'Neu')
    end

    it 'takes exactly as many files as allowed' do
      expect do
        per_file do
          post organisation_project_tickets_path(organisation, project),
               params: { ticket: { title: 'Neu', ticket_document_files: uploads(max[:ticket]) } }, headers: turbo
        end
      end.to change(TicketDocument, :count).by(max[:ticket]).and change(Ticket, :count).by(1)
    end

    it 'leaves a stored ticket as it was and shows what was typed' do
      ticket
      before = stored

      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Geändert', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo

      expect(stored).to eq(before)
      expect(ticket.reload.title).to eq('Fall')
      expect(response.body).to include('target="writing_surface"', CGI.escapeHTML(too_many(max[:ticket])), 'Geändert')
    end

    it 'names the reason on the page of a form without Turbo' do
      post organisation_project_tickets_path(organisation, project),
           params: { ticket: { title: 'Neu', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: page

      expect(response).to redirect_to(organisation_project_tickets_path(organisation, project))
      expect(flash[:alert]).to include(too_many(max[:ticket]))
    end

    it 'refuses all files for one over the file limit among small ones, before the ticket is written' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      before = stored

      post organisation_project_tickets_path(organisation, project),
           params: { ticket: { title: 'Neu', ticket_document_files: uploads(1) + uploads(1, bytes: 11) } }, headers: turbo

      expect(stored).to eq(before)
      expect(response.body).to include('Nichts gespeichert: teil-1.txt ist 1 MB groß')
    end

    it 'says that the ticket was saved without its files when storing them fails after its commit' do
      calls = 0
      allow(TicketDocument).to receive(:create!).and_wrap_original do |original, **attributes|
        calls += 1
        next original.call(**attributes) if calls == 1

        refused = TicketDocument.new(**attributes)
        refused.errors.add(:base, 'Speicher voll')
        raise ActiveRecord::RecordInvalid, refused
      end

      post organisation_project_tickets_path(organisation, project),
           params: { ticket: { title: 'Neu', ticket_document_files: uploads(2) } }, headers: turbo

      saved = Ticket.find_by!(title: 'Neu')
      expect(saved.ticket_documents).to be_empty
      expect(response.body).to include(CGI.escapeHTML('Ticket gespeichert, die Dateien nicht: Speicher voll'))
      # The surface comes back as the form of the saved ticket: sending it again changes
      # that ticket instead of creating a second one.
      expect(response.body).to include(organisation_project_ticket_path(organisation, project, saved))
    end
  end

  describe 'a comment' do
    it 'refuses one file more than allowed: no comment, no file, the reason as a flash, the form kept' do
      ticket
      before = stored

      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_document_files: uploads(max[:post] + 1) } }, headers: turbo

      expect(stored).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include('target="flash"', CGI.escapeHTML(too_many(max[:post])))
      expect(response.body).not_to include('new-post-composer')
    end

    it 'names the reason on the page of a form without Turbo' do
      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_document_files: uploads(max[:post] + 1) } }, headers: page

      expect(response).to redirect_to(organisation_project_ticket_path(organisation, project, ticket))
      expect(flash[:alert]).to eq(too_many(max[:post]))
    end

    it 'takes exactly as many files as allowed' do
      ticket

      expect do
        per_file do
          post organisation_project_ticket_posts_path(organisation, project, ticket),
               params: { post: { content: 'Hallo', post_document_files: uploads(max[:post]) } }, headers: turbo
        end
      end.to change(PostDocument, :count).by(max[:post]).and change(Post, :count).by(1)
    end

    it 'keeps neither the comment nor its other files when one file is refused' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      ticket
      before = stored

      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_document_files: uploads(1) + uploads(1, bytes: 11) } }, headers: turbo

      expect(stored).to eq(before)
      expect(response.body).to include(CGI.escapeHTML('Nichts gespeichert: teil-1.txt ist 1 MB groß'))
    end

    it 'keeps neither the comment nor a file when a file the check could not measure is refused by its model' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      allow(FileUploads::Batch).to(receive(:call).and_wrap_original { |_original, files:, **| files })
      ticket
      before = stored

      per_file do
        post organisation_project_ticket_posts_path(organisation, project, ticket),
             params: { post: { content: 'Hallo', post_document_files: uploads(1) + uploads(1, bytes: 11) } }, headers: turbo
      end

      expect(stored).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(CGI.escapeHTML('Datei ist zu groß (teil-1.txt, 1 MB)'))
    end

    it 'leaves a stored comment as it was when an edit brings one file too many' do
      post_record
      before = stored

      patch organisation_project_ticket_post_path(organisation, project, ticket, post_record),
            params: { post: { content: 'Neu', post_document_files: uploads(max[:post] + 1) } }, headers: turbo

      expect(stored).to eq(before)
      expect(post_record.reload.content.to_plain_text).not_to eq('Neu')
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(CGI.escapeHTML(too_many(max[:post])))
    end
  end

  describe 'a document' do
    it 'refuses a second file next to the first version: no document, no version, the reason as a flash' do
      before = stored
      files = uploads(2)

      post organisation_project_documents_path(organisation, project),
           params: { document: { document_versions_attributes: {
             '0' => { title: 'Plan', document_version_file: files.first },
             '1' => { title: 'Plan', document_version_file: files.last }
           } } }, headers: turbo

      expect(stored).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include('target="flash"', CGI.escapeHTML(too_many(max[:document])))
    end

    it 'refuses a new version over the file limit before the document is locked' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      document
      before = stored

      post create_version_organisation_project_document_path(organisation, project, document),
           params: { document_version: { title: 'Plan v2', document_version_file: uploads(1, bytes: 11).first } },
           headers: turbo

      expect(stored).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(CGI.escapeHTML('Nichts gespeichert: teil-1.txt ist 1 MB groß'))
    end
  end
end
