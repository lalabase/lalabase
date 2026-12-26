# frozen_string_literal: true

module ExtractionSupport
  def synthetic_pdf(empty: false)
    StringIO.new(MinimalPdf.pages(empty ? '' : 'Project notes'))
  end

  def expect_empty_extraction(version)
    # Poppler can return a page break. A failed extraction returns nil.
    expect(version.reload.plain_text_version).to match(/\A[[:space:]]*\z/)
    expect(version.text_status).to eq('empty')
    expect(version.plain_text_word_count).to eq(0)
  end
end
