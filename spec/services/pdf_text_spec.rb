# frozen_string_literal: true

require 'rails_helper'

# A PDF comes from whoever uploaded it. These examples hold the bounds that keep a
# crafted one from hanging the job that reads it (CVE-2026-159134, which hung
# pdf-reader, hangs Poppler just the same: 20 levels of the fan-out took 71 seconds).
# The real examples need pdftotext (poppler-utils), as production does.
RSpec.describe PdfText, :ci_guard do
  def pdf_file(bytes)
    file = Tempfile.new(['upload', '.pdf'], binmode: true)
    file.write(bytes)
    file.flush
    file
  end

  # The threads that wait for the processes PdfText starts, so an example can ask
  # whether a process is gone and how it ended.
  def watched_processes
    waiters = []
    allow(Process).to(receive(:detach).and_wrap_original { |original, pid| original.call(pid).tap { |waiter| waiters << waiter } })
    waiters
  end

  def seconds_taken
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  describe 'with pdftotext' do
    it 'reads every page, the pages apart by a line break, umlauts and the euro sign included' do
      file = pdf_file(MinimalPdf.pages('Angebot für die Küche: 450,00 €', 'Seite zwei: Größe 60 × 40 cm'))

      text = described_class.call(path: file.path)

      # How many blank lines Poppler writes around a page differs between its versions.
      expect(text.lines.map(&:strip).compact_blank).to eq(['Angebot für die Küche: 450,00 €', 'Seite zwei: Größe 60 × 40 cm'])
      expect(text).not_to include("\f")
      expect(text.encoding).to eq(Encoding::UTF_8)
      expect(text).to be_valid_encoding
    end

    # pdf-reader laid a page out as it stands, and so does -layout: without it, Poppler
    # reads each cell of a row as a block of its own, on a line of its own.
    it 'keeps the cells of a table row on one line' do
      file = pdf_file(MinimalPdf.row('Artikel', 'Menge', 'Preis'))

      text = described_class.call(path: file.path)

      expect(text.lines.map(&:squish).compact_blank).to eq(['Artikel Menge Preis'])
    end

    it 'fails for bytes that are no PDF, naming no file' do
      file = pdf_file('this is no pdf')

      expect { described_class.call(path: file.path) }
        .to raise_error(described_class::Failed, 'pdftotext ended with exit 1')
    end

    it 'ends a file of nested form XObjects within its time limit' do
      stub_const('PdfText::TIMEOUT_SECONDS', 1)
      stub_const('PdfText::TERM_GRACE_SECONDS', 0.2)
      file = pdf_file(MinimalPdf.fan_out(levels: 30))

      seconds = seconds_taken do
        expect { described_class.call(path: file.path) }
          .to raise_error(described_class::Failed, 'pdftotext took longer than 1 s')
      end

      expect(seconds).to be < 4
    end
  end

  describe 'the bounds of the process' do
    let(:file) { pdf_file(MinimalPdf.pages('x')) }

    it 'ends a run that takes too long, and the process with it' do
      stub_const('PdfText::COMMAND', %w[sleep 30])
      stub_const('PdfText::TIMEOUT_SECONDS', 0.5)
      waiters = watched_processes

      seconds = seconds_taken do
        expect { described_class.call(path: file.path) }
          .to raise_error(described_class::Failed, 'pdftotext took longer than 0.5 s')
      end

      expect(seconds).to be < 3
      expect(waiters.size).to eq(1)
      expect(waiters.first).not_to be_alive
      expect(waiters.first.value.termsig).to eq(Signal.list.fetch('TERM'))
    end

    it 'ends a run that closes its output and goes on, on the same clock' do
      stub_const('PdfText::COMMAND', ['sh', '-c', 'exec >&-; exec sleep 30'])
      stub_const('PdfText::TIMEOUT_SECONDS', 0.5)

      seconds = seconds_taken do
        expect { described_class.call(path: file.path) }
          .to raise_error(described_class::Failed, 'pdftotext took longer than 0.5 s')
      end

      expect(seconds).to be < 3
    end

    it 'kills a run that ignores the request to end' do
      stub_const('PdfText::COMMAND', ['sh', '-c', 'trap "" TERM; exec sleep 30'])
      stub_const('PdfText::TIMEOUT_SECONDS', 0.5)
      stub_const('PdfText::TERM_GRACE_SECONDS', 0.3)
      waiters = watched_processes

      expect { described_class.call(path: file.path) }.to raise_error(described_class::Failed, /took longer/)

      expect(waiters.size).to eq(1)
      expect(waiters.first).not_to be_alive
      expect(waiters.first.value.termsig).to eq(Signal.list.fetch('KILL'))
    end

    it 'takes the text up to the limit whole, and cuts one byte over it' do
      stub_const('PdfText::COMMAND', %w[cat])
      stub_const('PdfText::MAX_TEXT_BYTES', 300)
      allow(Rails.logger).to receive(:warn)

      expect(described_class.call(path: pdf_file('a' * 300).path)).to eq('a' * 300)
      expect(Rails.logger).not_to have_received(:warn)

      expect(described_class.call(path: pdf_file('a' * 301).path)).to eq('a' * 300)
      expect(Rails.logger).to have_received(:warn).with('[PdfText] text cut at 300 bytes').once
    end

    it 'cuts a longer text at its last line break within the limit, never inside a character' do
      stub_const('PdfText::COMMAND', %w[cat])
      stub_const('PdfText::MAX_TEXT_BYTES', 300)
      line = "x#{'ä' * 34}\n" # 70 bytes: the limit falls inside an ä of the fifth line

      expect(described_class.call(path: pdf_file(line * 6).path)).to eq(line * 4)
    end

    it 'ends a run that goes on writing once it has written enough, and says so in the log' do
      stub_const('PdfText::COMMAND', %w[yes])
      stub_const('PdfText::MAX_TEXT_BYTES', 300)
      waiters = watched_processes
      allow(Rails.logger).to receive(:warn)

      expect(described_class.call(path: file.path)).to eq("y\n" * 150)

      expect(waiters.first).not_to be_alive
      expect(Rails.logger).to have_received(:warn).with('[PdfText] text cut at 300 bytes')
    end

    it 'replaces a byte that is no UTF-8 instead of failing on it' do
      stub_const('PdfText::COMMAND', ['printf', '\\377ok'])

      expect(described_class.call(path: file.path)).to eq("\uFFFDok")
    end

    it 'gives the PDF on standard input and puts no file name into the command' do
      stub_const('PdfText::COMMAND', ['sh', '-c', 'echo "$0 $*"; cat'])

      text = described_class.call(path: pdf_file('the bytes').path)

      expect(text).to eq("sh \nthe bytes")
    end

    it 'hands the process PATH and nothing else of the environment' do
      stub_const('PdfText::COMMAND', %w[env])
      ENV['PDF_TEXT_SPEC_SECRET'] = 'not for a reader of foreign files'

      variables = described_class.call(path: file.path).lines.map { |line| line.split('=', 2).first }

      expect(variables).to eq(%w[PATH])
    ensure
      ENV.delete('PDF_TEXT_SPEC_SECRET')
    end

    it 'sets a CPU limit and no core file, and an address space limit on Linux only' do
      allow(Process).to receive(:spawn).and_call_original

      described_class.call(path: file.path)

      expect(Process).to have_received(:spawn) do |*, options|
        expect(options).to include(rlimit_cpu: 60, rlimit_core: 0, unsetenv_others: true)
        expect(options[:rlimit_as]).to eq(RUBY_PLATFORM.include?('linux') ? 2.gigabytes : nil)
      end
    end

    # The changelog and the notes for the deploy name these two.
    it 'gives a run 60 seconds and keeps 10 MB of its text' do
      expect([described_class::TIMEOUT_SECONDS, described_class::MAX_TEXT_BYTES]).to eq([60, 10.megabytes])
    end

    it 'names a run ended by a signal' do
      stub_const('PdfText::COMMAND', ['sh', '-c', 'kill -XCPU $$'])

      expect { described_class.call(path: file.path) }
        .to raise_error(described_class::Failed, 'pdftotext ended with signal XCPU')
    end

    it 'says that pdftotext is missing when it is not installed' do
      stub_const('PdfText::COMMAND', %w[pdftotext-of-nobody -])

      expect { described_class.call(path: file.path) }
        .to raise_error(described_class::Failed, 'pdftotext is not installed (the package poppler-utils): Errno::ENOENT')
    end

    it 'raises the missing file of the caller as it is' do
      expect { described_class.call(path: "#{file.path}.gone") }.to raise_error(Errno::ENOENT)
    end
  end
end
