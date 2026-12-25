# frozen_string_literal: true

require 'io/wait'

# Reads the text of a PDF with Poppler's pdftotext, in a process of its own that is
# ended once it runs too long, uses too much CPU or has written enough. A PDF comes from
# whoever uploaded it, and a crafted one can make a reader compute without end: until
# 2026-12-25 pdf-reader read PDFs here, inside the job's process, and a small file of
# nested form XObjects hung it for good (CVE-2026-159134). In a process of its own such
# a file costs one bounded run.
#
# The PDF goes in on standard input and the text comes out on standard output, so no
# file name stands in the command. The process gets no environment but PATH: nothing
# of the application's secrets reaches a reader of foreign files.
#
# ⚠️ A process that overruns is ended with TERM, a grace period and KILL, as
# Lalabase::Indexer::GitCloner#kill_process_tree! ends git. Not shared on purpose for
# now: that one drains stderr of a git run and always sends KILL after a fixed sleep,
# this one reads stdout with a cap and sends KILL only to a process still alive.
class PdfText
  class Failed < StandardError; end

  COMMAND = %w[pdftotext -q -enc UTF-8 -layout - -].freeze
  TIMEOUT_SECONDS = 60
  CPU_SECONDS = 60
  # Only set on Linux: macOS refuses an address space limit (setrlimit answers EINVAL).
  ADDRESS_SPACE_BYTES = 2.gigabytes
  MAX_TEXT_BYTES = 10.megabytes
  TERM_GRACE_SECONDS = 2
  READ_CHUNK_BYTES = 64.kilobytes

  def self.call(path:) = new(path:).call

  def initialize(path:)
    @path = path
  end

  # The text, pages apart by a line break as before, and at most MAX_TEXT_BYTES of it;
  # raises Failed with a reason that names no file.
  def call
    stdout, writer = IO.pipe
    waiter = start(writer)
    writer.close
    text = read_text(stdout, waiter)
    text = text.bytesize > MAX_TEXT_BYTES ? cut(text) : finished(text, waiter.value)
    text.force_encoding(Encoding::UTF_8).scrub.tr("\f", "\n")
  ensure
    writer&.close
    stop(waiter) if waiter&.alive?
    stdout&.close
  end

  private

  # A missing PDF raises from File.open as it is; only a missing program is Failed.
  def start(writer)
    ::File.open(@path, 'rb') { |pdf| Process.detach(spawn_reader(pdf, writer)) }
  end

  def spawn_reader(pdf, writer)
    Process.spawn({ 'PATH' => ENV.fetch('PATH', '/usr/bin:/bin') }, *COMMAND,
                  in: pdf, out: writer, err: ::File::NULL, unsetenv_others: true, **limits)
  rescue Errno::ENOENT => e
    raise Failed, "pdftotext is not installed (the package poppler-utils): #{e.class}"
  end

  # The CPU limit catches a run the clock would only catch later; a core file is never
  # written, whichever signal ends it.
  def limits
    found = { rlimit_cpu: CPU_SECONDS, rlimit_core: 0 }
    found[:rlimit_as] = ADDRESS_SPACE_BYTES if RUBY_PLATFORM.include?('linux')
    found
  end

  def read_text(stdout, waiter)
    deadline = clock + TIMEOUT_SECONDS
    text = String.new(encoding: Encoding::BINARY)
    loop do
      left = deadline - clock
      timed_out! unless left.positive?
      next unless stdout.wait_readable(left)

      chunk = stdout.read_nonblock(READ_CHUNK_BYTES, exception: false)
      break if chunk.nil?
      next if chunk == :wait_readable

      text << chunk
      return text if text.bytesize > MAX_TEXT_BYTES
    end
    timed_out! unless waiter.join([deadline - clock, 0].max)
    text
  end

  def finished(text, status)
    raise Failed, "pdftotext ended with #{describe(status)}" unless status.success?

    text
  end

  # A long PDF keeps the text up to the last line break within the limit, as a large
  # catalogue read whole by pdf-reader before had text: no line is cut in two, and no
  # character either, since a line break is never part of one in UTF-8. The process is
  # ended by #call's ensure.
  def cut(text)
    Rails.logger.warn("[PdfText] text cut at #{MAX_TEXT_BYTES} bytes")
    head = text.byteslice(0, MAX_TEXT_BYTES)
    line_end = head.rindex("\n")
    line_end ? head.byteslice(0, line_end + 1) : head
  end

  # The process is ended by #call's ensure, before the error reaches the caller.
  def timed_out!
    raise Failed, "pdftotext took longer than #{TIMEOUT_SECONDS} s"
  end

  def stop(waiter)
    signal(waiter, 'TERM')
    return if waiter.join(TERM_GRACE_SECONDS)

    signal(waiter, 'KILL')
    waiter.join
  end

  def signal(waiter, name)
    Process.kill(name, waiter.pid) if waiter.alive?
  rescue Errno::ESRCH
    nil
  end

  def describe(status)
    status.signaled? ? "signal #{Signal.signame(status.termsig)}" : "exit #{status.exitstatus}"
  end

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
