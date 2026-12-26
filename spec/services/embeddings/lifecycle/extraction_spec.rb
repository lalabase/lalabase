# frozen_string_literal: true

require_relative 'operations_support'
require_relative 'extraction_support'

RSpec.describe Embeddings::Lifecycle, 'extraction evidence', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'
  include ExtractionSupport

  before do
    allow(described_class::Release).to receive(:call).and_return(true)
    allow(described_class::Release).to receive(:installed?).and_return(true)
  end

  def synthetic_docx
    Zip::OutputStream.write_buffer do |zip|
      zip.put_next_entry('word/document.xml')
      zip.write('<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' \
                '<w:p><w:r><w:t>Project notes</w:t></w:r></w:p></w:body></w:document>')
      zip.put_next_entry('word/_rels/document.xml.rels')
      zip.write('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"/>')
    end.tap(&:rewind)
  end

  def new_version(kind = :pdf, empty: false)
    document = create(:document, organisation: org, project:)
    io = case kind
         when :pdf then synthetic_pdf(empty:)
         when :docx then synthetic_docx
         else StringIO.new('{\rtf1\ansi Project notes}')
         end
    mime = ExtractPlainTextProcessingService::SUPPORTED_CONTENT_TYPES.key(:"extract_text_from_#{kind}")
    file = { io:, filename: "example.#{kind}", content_type: mime, identify: false }
    version = create(:document_version, organisation: org, document:, document_version_file: file,
                                        plain_text_version: nil, plain_text_word_count: nil)
    document.update!(current_version: version)
    next_operation
    version
  end

  def verified_empty_pdf
    version = new_version(empty: true)
    service = ExtractPlainTextProcessingService.new(version, document_accessor: :document_version_file, log_label: 'test')
    expect(service.process).to be(false)
    expect_empty_extraction(version)
    version
  end

  %i[estimate plan].each do |step|
    it "does not price an unproven empty PDF during #{step} before installation" do
      allow(described_class::Release).to receive(:installed?).and_return(false)
      credential.update_column(:embedding_cost_per_1m_cents, 2)
      permit
      version = new_version
      version.update_columns(plain_text_version: '', plain_text_word_count: 0)
      next_operation
      if step == :estimate
        result = described_class::Overview.call { next_operation }
        expect(result[:organisations].sole).to include(payer: :operator, records: 0, incomplete: true, upper: nil)
        expect(result[:totals][:operator]).to include(unknown_bounds: 1, known_upper: nil, incomplete: 1)
      else
        expect_refusal(:unverified) { run_action(:plan, **target) }
      end
      expect(wire.calls).to be_empty
    end
  end

  it 'does not infer an empty file from an unverified blank mirror' do
    permit
    version = new_version
    version.update_columns(plain_text_version: '', plain_text_word_count: 0)
    expect_refusal(:unverified) { approve_plan }
  end

  it 'accepts a verified empty file and does not send its text' do
    permit
    verified_empty_pdf
    expect(hand_over(start_build).state).to eq('completed')
    expect(wire.calls).to be_empty
  end

  %i[ready complete].each do |action|
    it "does not accept an empty result from a previous PDF during #{action}" do
      permit
      version = verified_empty_pdf
      order = start_build
      order = transition(:ready, order) if action == :complete
      next_operation
      blob = ActiveStorage::Blob.create_and_upload!(io: synthetic_pdf, filename: 'changed.pdf', content_type: 'application/pdf', identify: false)
      version.document_version_file.attachment.update_column(:blob_id, blob.id)
      expect_refusal(:unverified) { transition(action, order) }
      expect(wire.calls).to be_empty
    end
  end

  def extract(version)
    service = ExtractPlainTextProcessingService.new(version, document_accessor: :document_version_file, log_label: 'test')
    expect(service.process).to be(true)
    version.reload.plain_text_version
  end

  def write(version, text)
    # The receipt covers the original extraction, including page breaks.
    # Fragments contain the text produced by the normal splitter.
    fragment = fragment_of(version, TextProcessingService.new(text).split_text_into_fragments.sole)
    next_operation
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [fragment.id])
  end

  %i[pdf docx rtf].each do |kind|
    it "keeps semantic search for a freshly extracted #{kind} after activation" do
      first_activation
      version = new_version(kind)
      allow(RTF::Document).to receive(:new).and_return(double('RTF::Document', to_text: 'Project notes')) if kind == :rtf
      text = extract(version)
      expect(text).to include('Project notes')
      write(version, text)
      expect(wire.calls.pluck(3)).to eq(['first'])
    end
  end

  %i[text checksum key service_name forged swapped missing].each do |change|
    it "does not trust an extraction after a change to #{change}" do
      first_activation
      version = new_version
      text = extract(version)
      blob = version.document_version_file.blob
      receipt = SystemSetting.find_by!(key: Embeddings::Extraction.key('DocumentVersion', version.id))
      expect(receipt.value).not_to include(text, blob.key)
      case change
      when :text
        text = 'Unrelated content'
        version.update_column(:plain_text_version, text)
      when :checksum then blob.update_column(:checksum, 'other')
      when :key then blob.update_column(:key, SecureRandom.hex)
      when :service_name then blob.update_column(:service_name, 'other')
      when :forged then receipt.update_column(:value, 'forged')
      when :swapped
        next_operation
        other = new_version
        extract(other)
        next_operation
        receipt.update_column(:value, SystemSetting.find_by!(key: Embeddings::Extraction.key('DocumentVersion', other.id)).value)
      when :missing then receipt.delete
      end
      write(version, text)
      expect(wire.calls).to be_empty
    end
  end

  it 'commits the local proof before delivery and permits the next verified offer' do
    first_activation
    version = new_version
    clear_enqueued_jobs
    DocumentVersionProcessingJob.new.perform(version)
    jobs = take(described_class::OperationsJob)
    expect(jobs).not_to be_empty
    jobs.each do |job|
      next_operation
      ActiveJob::Base.execute(job)
    end
    expect(wire.calls.pluck(3)).to eq(['first'])
    next_operation
    expect(customer_order.state).to eq('approved')
    expect(wire.calls.size).to eq(1)
  end

  it 'names the attachment every file type of the evidence carries' do
    names = Embeddings::Extraction::TYPES.index_with do |type|
      type.constantize.reflect_on_attachment(Embeddings::Extraction.attachment_name(type))&.name
    end
    expect(names).to eq('DocumentVersion' => :document_version_file, 'TicketDocument' => :ticket_document_file,
                        'PostDocument' => :post_document_file)
  end
end
