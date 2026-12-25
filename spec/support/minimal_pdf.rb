# frozen_string_literal: true

# Writes small, valid PDFs for specs that hand them to a real reader (PdfText), so
# no binary file with the metadata of somebody's machine is checked in. Text is set
# in Helvetica with WinAnsiEncoding, which holds the German letters and the euro sign.
module MinimalPdf
  CATALOG = '<< /Type /Catalog /Pages 2 0 R >>'
  FONT = '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>'

  module_function

  # One page per string.
  def pages(*texts)
    font = 3 + (2 * texts.size)
    objects = { 1 => CATALOG, font => FONT }
    kids = texts.each_with_index.map do |text, index|
      page = 3 + (2 * index)
      objects[page] = page_object(content: page + 1, resources: "/Font << /F1 #{font} 0 R >>")
      objects[page + 1] = stream(show(text))
      "#{page} 0 R"
    end
    objects[2] = "<< /Type /Pages /Kids [#{kids.join(' ')}] /Count #{texts.size} >>"
    document(objects)
  end

  # One page with the cells on one line, 200 points apart, as in a row of a table.
  def row(*cells)
    body = cells.each_with_index.map { |cell, index| show(cell, left: 72 + (200 * index)) }.join(' ')
    document(1 => CATALOG, 2 => '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
             3 => page_object(content: 4, resources: '/Font << /F1 5 0 R >>'), 4 => stream(body), 5 => FONT)
  end

  # The shape of CVE-2026-159134: every form XObject draws the next one twice, so a
  # page of `levels` forms asks a reader for 2**levels draws of the last one.
  def fan_out(levels:)
    first_form = 6
    objects = {
      1 => CATALOG,
      2 => '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
      3 => page_object(content: 4, resources: "/XObject << /N #{first_form} 0 R >> /Font << /F1 5 0 R >>"),
      4 => stream('/N Do'),
      5 => FONT
    }
    levels.times do |level|
      number = first_form + level
      last = level == levels - 1
      body = last ? show('x') : '/N Do /N Do'
      resources = last ? '/Font << /F1 5 0 R >>' : "/XObject << /N #{number + 1} 0 R >>"
      objects[number] = stream(body, "/Type /XObject /Subtype /Form /BBox [0 0 612 792] /Resources << #{resources} >>")
    end
    document(objects)
  end

  def page_object(content:, resources:)
    "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << #{resources} >> /Contents #{content} 0 R >>"
  end

  # Draws one run of text in font F1, on the first line of the page.
  def show(text, left: 72)
    "BT /F1 12 Tf #{left} 720 Td (#{literal(text)}) Tj ET"
  end

  def stream(body, dictionary = '')
    "<< #{dictionary} /Length #{body.bytesize} >>\nstream\n#{body}\nendstream"
  end

  # A PDF string in WinAnsi bytes: parentheses and backslashes escaped, every byte
  # above ASCII written as an octal escape.
  def literal(text)
    text.encode(Encoding::Windows_1252).bytes.map do |byte|
      if byte > 126 then format('\\%03o', byte)
      elsif [40, 41, 92].include?(byte) then "\\#{byte.chr}"
      else byte.chr
      end
    end.join
  end

  def document(objects)
    pdf = +"%PDF-1.4\n"
    offsets = {}
    objects.sort.each do |number, body|
      offsets[number] = pdf.bytesize
      pdf << "#{number} 0 obj\n#{body}\nendobj\n"
    end
    xref = pdf.bytesize
    size = objects.keys.max + 1
    pdf << "xref\n0 #{size}\n0000000000 65535 f \n"
    (1...size).each { |number| pdf << format("%010d 00000 n \n", offsets.fetch(number)) }
    pdf << "trailer\n<< /Size #{size} /Root 1 0 R >>\nstartxref\n#{xref}\n%%EOF\n"
  end
end
