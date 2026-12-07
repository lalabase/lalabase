# frozen_string_literal: true

require 'rails_helper'

# What:  The files of one request are checked before anything is written: at most
#        Lalabase::UploadLimits::MAX_FILES_PER_REQUEST of its kind, each at most the file
#        limit, and one file over either refuses them all.
# Type:  Service spec of FileUploads::Batch, the check the three writers ask first
#        (Actors::SaveTicket, PostUpdateService, Actors::SaveDocument and
#        Actors::SaveDocumentVersion).
# Why:   Until then a ticket or a comment took any number of files of any size, and a
#        file refused on the way stood next to files already stored. The writers' own
#        specs show that a refusal leaves no row; this one holds the rule itself.
RSpec.describe FileUploads::Batch, :ci_guard do
  def upload(bytes, name = 'plan.pdf')
    file = Tempfile.new(['upload', '.pdf'])
    file.binmode
    file.write('x' * bytes)
    file.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: file, filename: name, type: 'application/pdf')
  end

  def blob_of(byte_size, name = 'film.mov')
    ActiveStorage::Blob.create!(key: SecureRandom.base36(28), filename: name, content_type: 'video/quicktime',
                                byte_size: byte_size, checksum: Digest::MD5.base64digest('x'), service_name: 'test',
                                metadata: { identified: true, analyzed: true })
  end

  def refusal
    yield
    raise 'expected a refusal'
  rescue described_class::Refused => e
    e
  end

  it 'returns the files to store, without the empty entry a multiple file field sends' do
    files = [upload(1), upload(2)]

    expect(described_class.call(context: :ticket, files: ['', *files, nil])).to eq(files)
    expect(described_class.call(context: :post, files: nil)).to eq([])
  end

  {
    ticket: Lalabase::UploadLimits::MAX_FILES_PER_REQUEST[:ticket],
    post: Lalabase::UploadLimits::MAX_FILES_PER_REQUEST[:post],
    document: Lalabase::UploadLimits::MAX_FILES_PER_REQUEST[:document]
  }.each do |context, max|
    it "takes #{max} files for a #{context} and refuses one more, all of them" do
      expect(described_class.call(context: context, files: Array.new(max) { upload(1) }).size).to eq(max)

      error = refusal { described_class.call(context: context, files: Array.new(max + 1) { upload(1) }) }

      expect(error.code).to eq(:too_many_files)
      expect(error).to be_a(Actors::ActorError)
    end
  end

  it 'names the limit and the number chosen, in both languages and in the singular of a document' do
    files = Array.new(21) { upload(1) }

    I18n.with_locale(:de) do
      expect(refusal { described_class.call(context: :post, files: files) }.message)
        .to eq('Nichts gespeichert: Höchstens 20 Dateien auf einmal, gewählt waren 21.')
      expect(refusal { described_class.call(context: :document, files: files.first(2)) }.message)
        .to eq('Nichts gespeichert: Nur eine Datei auf einmal, gewählt waren 2.')
    end
    I18n.with_locale(:en) do
      expect(refusal { described_class.call(context: :post, files: files) }.message)
        .to eq('Nothing saved: at most 20 files at once, 21 were chosen.')
    end
  end

  describe 'the size of each file' do
    before { stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10) }

    it 'takes a file exactly at the limit and refuses one byte more, naming the file' do
      expect(described_class.call(context: :ticket, files: [upload(10)]).size).to eq(1)

      error = refusal { described_class.call(context: :ticket, files: [upload(11, 'big.pdf')]) }

      expect(error.code).to eq(:file_too_large)
      I18n.with_locale(:de) do
        expect(refusal { described_class.call(context: :ticket, files: [upload(11, 'big.pdf')]) }.message)
          .to eq('Nichts gespeichert: big.pdf ist 1 MB groß, eine Datei darf höchstens 1 MB groß sein.')
      end
    end

    it 'refuses the whole list for one file over the limit among small ones' do
      error = refusal { described_class.call(context: :post, files: [upload(1), upload(11), upload(1)]) }

      expect(error.code).to eq(:file_too_large)
    end
  end

  it 'measures a signed blob id by the size recorded at its blob' do
    limit = Lalabase::UploadLimits::MAX_FILE_BYTES

    expect(described_class.call(context: :ticket, files: [blob_of(limit).signed_id]).size).to eq(1)
    expect(refusal { described_class.call(context: :ticket, files: [blob_of(limit + 1).signed_id]) }.code)
      .to eq(:file_too_large)
  end

  it 'counts a value it cannot measure and leaves it to the model' do
    expect(described_class.call(context: :document, files: ['not-a-signed-id'])).to eq(['not-a-signed-id'])
    expect(refusal { described_class.call(context: :document, files: %w[a b]) }.code).to eq(:too_many_files)
  end

  it 'raises for a value that is no list and for a kind of request it does not know' do
    expect { described_class.call(context: :ticket, files: { '0' => upload(1) }) }.to raise_error(ArgumentError, /must be a list/)
    expect { described_class.call(context: :note, files: []) }.to raise_error(KeyError)
  end

  it 'logs and announces each refusal once, with its numbers and no file name' do
    events = []
    allow(Rails.logger).to receive(:warn).and_call_original

    ActiveSupport::Notifications.subscribed(->(*args) { events << args.last }, Lalabase::UploadLimits::EVENT) do
      refusal { described_class.call(context: :document, files: [upload(1), upload(1)]) }
    end

    expect(events).to eq([{ layer: :batch, reason: :too_many_files, limit: 1, context: :document, count: 2 }])
    expect(Rails.logger).to have_received(:warn)
      .with('[UploadLimits] upload refused: layer=batch reason=too_many_files limit=1 context=document count=2').once
  end
end
