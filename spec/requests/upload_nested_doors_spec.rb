# frozen_string_literal: true

require 'rails_helper'

# What:  A comment and a document take new files only through their own fields, which
#        the checks of Lalabase::UploadLimits stand behind. The nested attributes of the
#        two models carry no file any more: a file sent there is dropped, and what the
#        forms send there still works (removing a file of a comment, the first version
#        of a new document).
# Type:  Request spec through the whole stack, a signed-in member who could write both.
#        :ci_guard.
# Why:   Until then `post[post_documents_attributes][n][post_document_file]` stored a
#        file past FileUploads::Batch and without its processing job, and an update of a
#        document (`document[document_versions_attributes]`) created versions past
#        Actors::SaveDocumentVersion: without a number, without the document's lock,
#        without a check of their files. No form sends either; both were doors anyway.
RSpec.describe 'Nested attributes take no file', :ci_guard, type: :request do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:ticket) { create(:ticket, project: project, organisation: organisation, creator: user) }
  let(:post_record) { create(:post, ticket: ticket, organisation: organisation, user: user) }
  let(:document) { create(:document, project: project, organisation: organisation) }
  let(:turbo) { { 'Accept' => 'text/vnd.turbo-stream.html, text/html, application/xhtml+xml' } }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation))
    sign_in user
  end

  after { ActsAsTenant.current_tenant = nil }

  def upload(name = 'notiz.txt')
    Rack::Test::UploadedFile.new(StringIO.new('x'), 'text/plain', original_filename: name)
  end

  describe 'a comment' do
    # Without its file the nested entry is an empty document, which its model refuses:
    # such a request (no form sends it) stores nothing at all.
    it 'stores no file sent as a nested attribute, on a new comment and on an edit' do
      post_record

      post organisation_project_ticket_posts_path(organisation, project, ticket),
           params: { post: { content: 'Hallo', post_documents_attributes: { '0' => { post_document_file: upload } } } },
           headers: turbo
      patch organisation_project_ticket_post_path(organisation, project, ticket, post_record),
            params: { post: { content: 'Neu', post_documents_attributes: { '0' => { post_document_file: upload } } } },
            headers: turbo

      expect(PostDocument.count).to eq(0)
      expect(ActiveStorage::Blob.count).to eq(0)
    end

    it 'still removes a file of the comment through the box of the edit form (the control)' do
      kept = PostDocument.create!(post: post_record, post_document_file: upload('bleibt.txt'))
      removed = PostDocument.create!(post: post_record, post_document_file: upload('weg.txt'))

      patch organisation_project_ticket_post_path(organisation, project, ticket, post_record),
            params: { post: { content: 'Neu', post_documents_attributes: {
              '0' => { id: kept.id, _destroy: '0' }, '1' => { id: removed.id, _destroy: '1' }
            } } }, headers: turbo

      expect(post_record.reload.post_documents).to eq([kept])
    end
  end

  describe 'a document' do
    it 'creates no version from the nested attributes of an update, and still saves the title' do
      current = create(:document_version, document: document, organisation: organisation, number: 1)
      document.update!(current_version: current)
      blobs = ActiveStorage::Blob.count

      patch organisation_project_document_path(organisation, project, document),
            params: { document: { title: 'Plan', document_versions_attributes: {
              '0' => { title: 'Nebenbei', document_version_file: upload }
            } } }, headers: turbo

      expect(document.document_versions.reload).to eq([current])
      expect(current.reload.title).to eq('Plan')
      expect(ActiveStorage::Blob.count).to eq(blobs)
    end

    it 'still creates a new document with its first version through the form (the control)' do
      expect do
        post organisation_project_documents_path(organisation, project),
             params: { document: { document_versions_attributes: { '0' => { title: 'Plan', document_version_file: upload } } } },
             headers: turbo
      end.to change(Document, :count).by(1).and change(DocumentVersion, :count).by(1)

      expect(DocumentVersion.last.number).to eq(1)
    end
  end
end
