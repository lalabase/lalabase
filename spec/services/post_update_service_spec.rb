# frozen_string_literal: true

require 'rails_helper'

# What:  A comment and its files are saved as one write: both or neither. The files are
#        checked before anything is written, and a failure answers with the post and the
#        reason.
# Type:  Service spec with real records (until 2026-12-07 it ran on doubles, which is how
#        the commit of a failed comment went unseen).
# Why:   The service returned from inside its transaction when the files failed, and a
#        return commits: the comment stayed without its files, and the person sent it again.
RSpec.describe PostUpdateService do
  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let(:project) { create(:project, organisation: organisation) }
  let(:ticket) { create(:ticket, project: project, organisation: organisation, creator: user) }

  before do
    ActsAsTenant.current_tenant = organisation
    create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation))
  end

  after { ActsAsTenant.current_tenant = nil }

  before { allow(PostDocumentProcessingJob).to receive(:perform_later) }

  # Paused for Prosopite where several files are stored: Active Storage runs its callbacks
  # once per file (the attachment, the touch of its record), bounded by
  # Lalabase::UploadLimits::MAX_FILES_PER_REQUEST.
  def per_file(&) = Prosopite.pause(&)

  def upload(bytes = 1, name = 'notiz.txt')
    Rack::Test::UploadedFile.new(StringIO.new('x' * bytes), 'text/plain', original_filename: name)
  end

  def save(files:, id: nil, content: 'Hallo')
    described_class.call(ticket: ticket, params: { content: content }, id: id, files: files, current_user: user)
  end

  it 'saves a new comment with its files' do
    result = nil
    expect { result = per_file { save(files: [upload, upload]) } }
      .to change(Post, :count).by(1).and change(PostDocument, :count).by(2)

    expect(result).to be_success
    expect(result.resource).to be_persisted
    expect(result.resource.post_documents.count).to eq(2)
  end

  it 'saves a comment without files' do
    expect { expect(save(files: nil)).to be_success }.to change(Post, :count).by(1)
    expect(PostDocument.count).to eq(0)
  end

  it 'adds files to a stored comment' do
    stored = save(files: nil).resource

    expect { expect(save(files: [upload], id: stored.id, content: 'Neu')).to be_success }
      .to change(PostDocument, :count).by(1)
    expect(stored.reload.content.to_plain_text).to eq('Neu')
  end

  it 'keeps neither the comment nor a file when the model of one file refuses it' do
    stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
    allow(FileUploads::Batch).to receive(:call) { |files:, **| files.compact_blank }
    ticket
    before = counts
    result = per_file { save(files: [upload(1), upload(11, 'gross.txt')]) }

    expect(counts).to eq(before)
    expect(result).not_to be_success
    expect(result.code).to eq(:validation_failed)
    expect(result.resource).to be_a(Post).and be_new_record
    expect(PostDocumentProcessingJob).not_to have_received(:perform_later)
  end

  it 'leaves a stored comment as it was when its new files fail' do
    stored = save(files: nil, content: 'Alt').resource
    stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
    allow(FileUploads::Batch).to receive(:call) { |files:, **| files.compact_blank }

    expect(save(files: [upload(11)], id: stored.id, content: 'Neu')).not_to be_success
    expect(stored.reload.content.to_plain_text).to eq('Alt')
  end

  it 'refuses one file too many before anything is written, with the reason and the post' do
    ticket
    before = counts
    result = save(files: Array.new(Lalabase::UploadLimits::MAX_FILES_PER_REQUEST[:post] + 1) { upload })

    expect(counts).to eq(before)
    expect(result).not_to be_success
    expect(result.code).to eq(:too_many_files)
    expect(result.errors).to eq([I18n.t('services.file_uploads.refusals.too_many_files', count: 20, chosen: 21)])
    expect(result.resource).to be_a(Post)
  end

  it 'answers a failure of the comment itself with its validation, and writes no file' do
    ticket
    before = counts
    result = save(files: [upload], content: '')

    expect(counts).to eq(before)
    expect(result).not_to be_success
    expect(result.code).to eq(:validation_failed)
  end

  it 'catches an unexpected error and answers with the post' do
    allow(Actors::SavePost).to receive(:new).and_wrap_original do |original, **arguments|
      original.call(**arguments).tap { |actor| allow(actor).to receive(:call).and_raise('kaputt') }
    end

    result = save(files: nil)

    expect(result).not_to be_success
    expect(result.errors).to eq(['kaputt'])
    expect(result.resource).to be_a(Post)
  end

  def counts
    { posts: Post.count, post_documents: PostDocument.count, blobs: ActiveStorage::Blob.count }
  end
end
