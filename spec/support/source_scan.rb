# frozen_string_literal: true

# The reader of the single-owner guards (media_limits_single_owner_spec.rb,
# upload_limits_single_owner_spec.rb): which files count as source, how a number may be
# typed, and which lines a pattern finds. Once, so that both guards read the same files.
module SourceScan
  DIRECTORIES = %w[app lib config].freeze
  EXTENSIONS = %w[rb rake erb js].freeze

  module_function

  def files
    DIRECTORIES.flat_map { |directory| Rails.root.glob("#{directory}/**/*.{#{EXTENSIONS.join(',')}}") }
               .map { |file| file.relative_path_from(Rails.root).to_s }
               .sort
  end

  # A number as it may be typed: its digits, an underscore allowed between any two, and
  # neither a digit nor an underscore on either side (150_000_000 is another number).
  def literal(number)
    /(?<![\d_])#{number.to_s.chars.join('_?')}(?![\d_])/
  end

  # "path:line" for every line of the given files that the pattern finds, comments included.
  def findings(pattern, within)
    within.flat_map do |file|
      Rails.root.join(file).each_line.with_index(1).filter_map do |line, number|
        "#{file}:#{number}" if line.scrub.match?(pattern)
      end
    end
  end
end
