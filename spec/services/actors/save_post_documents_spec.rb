# frozen_string_literal: true

require 'rails_helper'

# What:  The files of a comment are stored one PostDocument each, with a processing job
#        after the commit; a file its model refuses fails the whole call, so none of the
#        files stays.
# Type:  Actor spec with real records.
# Why:   Until 2026-12-07 the actor created with `create`: a refused file was dropped
#        without a word and the others were kept, and the call answered success.
RSpec.describe Actors::SavePostDocuments do
  let(:organisation) { create(:organisation) }
  let(:project) { create(:project, organisation: organisation) }
  let(:ticket) { create(:ticket, project: project, organisation: organisation) }
  let(:post_record) { create(:post, ticket: ticket, organisation: organisation) }

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  # Paused for Prosopite where several files are stored: Active Storage runs its callbacks
  # once per file (the attachment, the touch of its record), bounded by
  # Lalabase::UploadLimits::MAX_FILES_PER_REQUEST.
  def per_file(&) = Prosopite.pause(&)

  def upload(bytes = 1, name = 'notiz.txt')
    Rack::Test::UploadedFile.new(StringIO.new('x' * bytes), 'text/plain', original_filename: name)
  end

  before { allow(PostDocumentProcessingJob).to receive(:perform_later) }

  it 'stores one document per file and schedules its processing after the commit' do
    expect do
      result = per_file { described_class.call(post: post_record, files: [upload, upload]) }

      expect(result).to be_success
      expect(result.resource).to eq(post_record)
    end.to change(PostDocument, :count).by(2)
    expect(PostDocumentProcessingJob).to have_received(:perform_later).twice
  end

  it 'leaves out the empty entries a multiple file field sends' do
    expect { described_class.call(post: post_record, files: ['', nil, upload]) }.to change(PostDocument, :count).by(1)
  end

  it 'stores none of the files when its model refuses one, and schedules nothing' do
    stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
    post_record

    result = nil
    expect do
      result = per_file { described_class.call(post: post_record, files: [upload(1), upload(11, 'gross.txt')]) }
    end.not_to change(PostDocument, :count)

    expect(PostDocumentProcessingJob).not_to have_received(:perform_later)
    expect(result).not_to be_success
    expect(result.code).to eq(:validation_failed)
    expect(result.errors.join).to include('gross.txt')
  end
end
