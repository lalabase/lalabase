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
  include UploadFiles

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
    Array.new(count) { |index| text_upload(bytes, "teil-#{index + 1}.txt") }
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

  def surface
    Nokogiri::HTML.fragment(Nokogiri::HTML.fragment(response.body).at_css('turbo-stream template').inner_html)
  end

  # What the form of the answer has chosen: the tags as typed, the assignees as ids.
  def chosen_in_surface
    { tags: surface.at_css('[name="ticket[tag_list]"]')['value'],
      assignees: surface.css('[name="ticket[assignee_ids][]"] option[selected]').pluck('value').compact_blank }
  end

  # Whether the form asks before it closes: it holds something that is not stored.
  def unsaved(root = surface)
    root.at_css('.writing-surface')['data-neo-writing-surface-unsaved-value']
  end

  # The flashes of the answer that stand until they are closed. Where a flash is all that
  # says why nothing was saved, it must not fade while the person looks elsewhere.
  def lasting_flashes
    Nokogiri::HTML.fragment(response.body)
                  .css('turbo-stream[target="flash"] [data-neo-flash-auto-hide-value="false"]').map { |flash| flash.text.squish }
  end

  # As in production: an unexpected error is answered, not raised.
  def without_reraise
    original = Rails.application.config.x.actors.reraise_unexpected
    Rails.application.config.x.actors.reraise_unexpected = false
    yield
  ensure
    Rails.application.config.x.actors.reraise_unexpected = original
  end

  def too_many(count)
    I18n.t('services.file_uploads.refusals.too_many_files', count: count, chosen: count + 1, locale: :de)
  end

  describe 'a ticket' do
    it 'refuses one file more than allowed: no ticket, no file, no temporary file, the reason in the surface' do
      before = stored_rows

      watching_temporary_files do |written|
        events = upload_refusals do
          post organisation_project_tickets_path(organisation, project),
               params: { ticket: { title: 'Neu', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo
        end

        expect(written.size).to eq(max[:ticket] + 1)
        expect(written.map(&:path)).to all(be_nil)
        expect(events.map { |event| event.slice(:layer, :reason) }).to eq([{ layer: :batch, reason: :too_many_files }])
      end
      expect(stored_rows).to eq(before)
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
      before = stored_rows

      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Geändert', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(ticket.reload.title).to eq('Fall')
      expect(response.body).to include('target="writing_surface"', CGI.escapeHTML(too_many(max[:ticket])), 'Geändert')
    end

    it 'leaves the tags and the assignees of a stored ticket as they were, and draws the chosen ones' do
      ticket.update!(tag_list: 'alt')
      before = stored_rows

      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Fall', tag_list: 'neu', assignee_ids: ['', user.id],
                                ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(Ticket.find(ticket.id).tag_list).to eq(['alt'])
      expect(Tag.where(name: 'neu')).to be_empty
      expect(ticket.ticket_assignments.reload).to be_empty
      expect(chosen_in_surface).to eq(tags: 'neu', assignees: [user.id])
    end

    it 'leaves the tags and the assignees of a stored ticket that were taken away, and draws none' do
      ticket.update!(tag_list: 'alt')
      ticket.assignees << user

      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Fall', tag_list: '', assignee_ids: [''],
                                ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo

      expect(Ticket.find(ticket.id)).to have_attributes(tag_list: ['alt'], assignees: [user])
      expect(chosen_in_surface).to eq(tags: '', assignees: [])
    end

    it 'keeps the files ticked for removal ticked, and stored' do
      kept = create(:ticket_document, ticket: ticket, organisation: organisation)
      marked = create(:ticket_document, ticket: ticket, organisation: organisation)

      per_file do
        patch organisation_project_ticket_path(organisation, project, ticket),
              params: { ticket: { title: 'Fall', remove_document_ids: [marked.id],
                                  ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo
      end

      boxes = surface.css('[name="ticket[remove_document_ids][]"]')
      expect(boxes.pluck('value')).to contain_exactly(kept.id, marked.id)
      expect(boxes.select { |box| box['checked'] }.pluck('value')).to eq([marked.id])
      expect(TicketDocument.where(id: marked.id)).to exist
    end

    it 'asks before the form closes only where it holds something that is not stored' do
      get new_organisation_project_ticket_path(organisation, project), headers: { 'Turbo-Frame' => 'writing_surface' }
      expect(unsaved(Nokogiri::HTML.fragment(response.body))).to eq('false')

      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Geändert', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo
      expect(unsaved).to eq('true')

      # The file field below the description sends files and nothing else: the form that
      # names the reason holds what is stored.
      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo
      expect(response.body).to include(CGI.escapeHTML(too_many(max[:ticket])))
      expect(unsaved).to eq('false')
    end

    it 'draws the form of a new ticket with the tags and the assignees that were chosen' do
      post organisation_project_tickets_path(organisation, project),
           params: { ticket: { title: 'Neu', tag_list: 'eilig, kunde', assignee_ids: ['', user.id],
                               ticket_document_files: uploads(max[:ticket] + 1) } }, headers: turbo

      expect(chosen_in_surface).to eq(tags: 'eilig, kunde', assignees: [user.id])
    end

    it 'names the reason on the page of a form without Turbo' do
      post organisation_project_tickets_path(organisation, project),
           params: { ticket: { title: 'Neu', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: page

      expect(response).to redirect_to(organisation_project_tickets_path(organisation, project))
      expect(flash[:alert]).to include(too_many(max[:ticket]))
    end

    it 'refuses all files for one over the file limit among small ones, before the ticket is written' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      before = stored_rows

      post organisation_project_tickets_path(organisation, project),
           params: { ticket: { title: 'Neu', ticket_document_files: uploads(1) + uploads(1, bytes: 11) } }, headers: turbo

      expect(stored_rows).to eq(before)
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
           params: { ticket: { title: 'Neu', assignee_ids: [user.id], ticket_document_files: uploads(2) } }, headers: turbo

      saved = Ticket.find_by!(title: 'Neu')
      expect(saved.ticket_documents).to be_empty
      # Only the files are missing, as the answer says.
      expect(saved.assignees).to eq([user])
      expect(response.body).to include(CGI.escapeHTML('Ticket gespeichert, die Dateien nicht: Speicher voll'))
      # The surface comes back as the form of the saved ticket: sending it again changes
      # that ticket instead of creating a second one.
      expect(response.body).to include(organisation_project_ticket_path(organisation, project, saved))
      expect(unsaved).to eq('false')
    end

    it 'asks before the form of a saved ticket closes with files that are still to be removed' do
      marked = create(:ticket_document, ticket: ticket, organisation: organisation)
      allow(TicketDocument).to receive(:create!).and_raise(ActiveRecord::RecordInvalid, TicketDocument.new)

      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Fall', remove_document_ids: [marked.id], ticket_document_files: uploads(1) } }, headers: turbo

      expect(response.body).to include('Ticket gespeichert, die Dateien nicht')
      expect(TicketDocument.where(id: marked.id)).to exist
      expect(unsaved).to eq('true')
    end

    it 'names an error of the ticket itself once, next to the files that were fine' do
      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: '', ticket_document_files: uploads(1) } }, headers: turbo

      expect(surface.css('.writing-surface__errors li').size).to eq(1)
      expect(TicketDocument.count).to eq(0)
    end

    it 'names the reason of a refused edit on the page of a form without Turbo' do
      patch organisation_project_ticket_path(organisation, project, ticket),
            params: { ticket: { title: 'Neu', ticket_document_files: uploads(max[:ticket] + 1) } }, headers: page

      expect(response).to redirect_to(organisation_project_tickets_path(organisation, project, ticket_id: ticket.id))
      expect(flash[:alert]).to eq(too_many(max[:ticket]))
    end

    it 'says so when an edit fails unexpectedly, in the surface and without the text of the exception' do
      ticket
      allow(TicketDocumentSync).to receive(:call).and_raise(IOError, 'disk /srv/storage is full')

      without_reraise do
        patch organisation_project_ticket_path(organisation, project, ticket),
              params: { ticket: { title: 'Fall', ticket_document_files: uploads(1) } }, headers: turbo
      end

      expect(response.body).to include('action="replace" target="writing_surface"',
                                       CGI.escapeHTML(I18n.t('flash.tickets.save_error', locale: :de)))
      expect(response.body).not_to include('disk /srv/storage')
    end
  end

  describe 'a comment' do
    it 'refuses one file more than allowed: no comment, no file, the reason as a flash, the form kept' do
      ticket
      before = stored_rows

      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_document_files: uploads(max[:post] + 1) } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(lasting_flashes).to eq([too_many(max[:post])])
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
      before = stored_rows

      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_document_files: uploads(1) + uploads(1, bytes: 11) } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(response.body).to include(CGI.escapeHTML('Nichts gespeichert: teil-1.txt ist 1 MB groß'))
    end

    it 'keeps neither the comment nor a file when a file the check could not measure is refused by its model' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      allow(FileUploads::Batch).to(receive(:call).and_wrap_original { |_original, files:, **| files })
      ticket
      before = stored_rows

      per_file do
        post organisation_project_ticket_posts_path(organisation, project, ticket),
             params: { post: { content: 'Hallo', post_document_files: uploads(1) + uploads(1, bytes: 11) } }, headers: turbo
      end

      expect(stored_rows).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(CGI.escapeHTML('Datei ist zu groß (teil-1.txt, 1 MB)'))
    end

    it 'answers an unexpected error with the general text of the action, never with its own' do
      post_record
      allow(Actors::SavePostDocuments).to receive(:call).and_raise(IOError, 'disk /srv/storage is full')

      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_document_files: uploads(1) } }, headers: turbo
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(I18n.t('flash.posts.create_error', locale: :de))
      expect(response.body).not_to include('disk /srv/storage')

      patch organisation_project_ticket_post_path(organisation, project, ticket, post_record),
            params: { post: { content: 'Neu', post_document_files: uploads(1) } }, headers: turbo
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include(I18n.t('flash.posts.update_error', locale: :de))
      expect(response.body).not_to include('disk /srv/storage')
      expect(Post.where(ticket: ticket)).to eq([post_record])
    end

    it 'leaves a stored comment as it was when an edit brings one file too many' do
      post_record
      before = stored_rows

      patch organisation_project_ticket_post_path(organisation, project, ticket, post_record),
            params: { post: { content: 'Neu', post_document_files: uploads(max[:post] + 1) } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(post_record.reload.content.to_plain_text).not_to eq('Neu')
      expect(response).to have_http_status(:unprocessable_content)
      expect(lasting_flashes).to eq([too_many(max[:post])])
    end
  end

  describe 'a document' do
    it 'refuses a second file next to the first version: no document, no version, the reason as a flash' do
      before = stored_rows
      files = uploads(2)

      post organisation_project_documents_path(organisation, project),
           params: { document: { document_versions_attributes: {
             '0' => { title: 'Plan', document_version_file: files.first },
             '1' => { title: 'Plan', document_version_file: files.last }
           } } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(lasting_flashes).to contain_exactly(end_with(too_many(max[:document])))
    end

    it 'refuses the first version over the file limit: no document' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      before = stored_rows

      post organisation_project_documents_path(organisation, project),
           params: { document: { document_versions_attributes: {
             '0' => { title: 'Plan', document_version_file: uploads(1, bytes: 11).first }
           } } }, headers: turbo

      expect(stored_rows).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(lasting_flashes).to contain_exactly(include('Nichts gespeichert: teil-1.txt ist 1 MB groß'))
    end

    it 'refuses a new version over the file limit before the document is locked' do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      document
      expect_any_instance_of(Document).not_to receive(:lock!)
      before = stored_rows

      post create_version_organisation_project_document_path(organisation, project, document),
           params: { document_version: { title: 'Plan v2', document_version_file: uploads(1, bytes: 11).first } },
           headers: turbo

      expect(stored_rows).to eq(before)
      expect(response).to have_http_status(:unprocessable_content)
      expect(lasting_flashes).to contain_exactly(start_with('Nichts gespeichert: teil-1.txt ist 1 MB groß'))
    end
  end
end
