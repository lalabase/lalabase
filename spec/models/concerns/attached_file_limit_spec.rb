# frozen_string_literal: true

require 'rails_helper'

# What:  A ticket file, a comment file and a document version take a file of at most
#        Lalabase::UploadLimits::MAX_FILE_BYTES, whoever writes them; only the file attached
#        in this save is measured, and the codebase import and a stock rewrite are exempt.
# Type:  Model spec of the concern AttachedFileLimit, once per carrier. :ci_guard.
# Why:   Until then the three models checked that a file was there and nothing else. The
#        body limit and the check of a request's files refuse earlier, at the doors; this is
#        the rule a record cannot be saved past, for every writer that comes later as well.
#
# Most examples lower the limit to ten bytes: the boundary is the same comparison at any
# size, and a file of fifty megabytes per example is a disk to write, not a test. One example
# keeps the real number, with a blob whose size is recorded and whose bytes do not exist.
RSpec.describe AttachedFileLimit, :ci_guard do
  let(:organisation) { create(:organisation) }
  let(:project) { create(:project, organisation: organisation) }
  let(:ticket) { create(:ticket, project: project, organisation: organisation) }
  let(:post_record) { create(:post, ticket: ticket, organisation: organisation) }
  let(:document) { create(:document, project: project, organisation: organisation) }

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def file_of(bytes)
    { io: StringIO.new('x' * bytes), filename: 'plan.pdf', content_type: 'application/pdf' }
  end

  carriers = {
    TicketDocument => [:ticket_document_file, ->(spec) { TicketDocument.new(ticket: spec.ticket, organisation: spec.organisation) }],
    PostDocument => [:post_document_file, ->(spec) { PostDocument.new(post: spec.post_record, organisation: spec.organisation) }],
    DocumentVersion => [:document_version_file,
                        ->(spec) { DocumentVersion.new(document: spec.document, organisation: spec.organisation, title: 'Plan') }]
  }

  carriers.each do |model, (attribute, build)|
    describe model.name do
      let(:record) { build.call(self) }

      before { stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10) }

      it 'takes a file exactly at the limit and refuses one byte more, naming file, size and limit' do
        record.public_send(attribute).attach(file_of(10))
        expect(record).to be_valid

        other = build.call(self)
        other.public_send(attribute).attach(file_of(11))

        expect(other).not_to be_valid
        expect(other.errors.details[attribute]).to include(a_hash_including(error: :file_too_large, filename: 'plan.pdf'))
        I18n.with_locale(:de) do
          expect(other.errors.full_messages_for(attribute))
            .to eq(['Datei ist zu groß (plan.pdf, 1 MB): höchstens 1 MB je Datei.'])
        end
      end

      it 'stores nothing for a refused file: no row, no blob, no bytes in the storage' do
        record.public_send(attribute).attach(file_of(11))

        expect { record.save }.not_to change(ActiveStorage::Blob, :count)
        expect(record).not_to be_persisted
        expect(ActiveStorage::Blob.service).not_to be_exist(record.public_send(attribute).blob.key)
      end

      it 'measures only the file attached in this save, never one that is stored already' do
        record.public_send(attribute).attach(file_of(10))
        record.save!
        stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 5)

        expect(record.reload).to be_valid
      end

      it 'holds neither the codebase import nor a rewrite of a stored file to the limit' do
        %i[archive_import stock].each do |origin|
          exempt = build.call(self)
          exempt.file_origin = origin
          exempt.public_send(attribute).attach(file_of(11))

          expect(exempt).to be_valid, origin.to_s
        end
      end
    end
  end

  it 'refuses a signed blob id of a blob above the real limit, read from the blob row' do
    limit = Lalabase::UploadLimits::MAX_FILE_BYTES
    blob = ActiveStorage::Blob.create!(key: SecureRandom.base36(28), filename: 'film.mov', content_type: 'video/quicktime',
                                       byte_size: limit + 1, checksum: Digest::MD5.base64digest('x'), service_name: 'test',
                                       metadata: { identified: true, analyzed: true })
    version = DocumentVersion.new(document: document, organisation: organisation, title: 'Film')
    version.document_version_file.attach(blob.signed_id)

    expect(version).not_to be_valid
    expect(version.errors.details[:document_version_file]).to include(a_hash_including(error: :file_too_large, max: 50))

    blob.update_columns(byte_size: limit)
    at_limit = DocumentVersion.new(document: document, organisation: organisation, title: 'Film')
    at_limit.document_version_file.attach(blob.signed_id)
    expect(at_limit).to be_valid
  end

  it 'raises for an origin it does not know, instead of taking it as no limit' do
    record = TicketDocument.new(ticket: ticket, organisation: organisation)
    record.file_origin = :archive
    record.ticket_document_file.attach(file_of(1))

    expect { record.valid? }.to raise_error(ArgumentError, /unknown file origin :archive/)
  end

  it 'logs and announces each refusal with its numbers and no file name' do
    stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
    events = []
    allow(Rails.logger).to receive(:warn).and_call_original
    record = PostDocument.new(post: post_record, organisation: organisation)
    record.post_document_file.attach(file_of(11))

    ActiveSupport::Notifications.subscribed(->(*args) { events << args.last }, Lalabase::UploadLimits::EVENT) do
      record.valid?
    end

    expect(events).to eq([{ layer: :model, reason: :file_too_large, limit: 10, byte_size: 11, record: 'PostDocument' }])
    expect(Rails.logger).to have_received(:warn)
      .with('[UploadLimits] upload refused: layer=model reason=file_too_large limit=10 byte_size=11 record=PostDocument')
  end
end
