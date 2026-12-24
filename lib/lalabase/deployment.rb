# frozen_string_literal: true

module Lalabase
  # What runs here and since when, for the admin area: the dashboard and the page
  # "System-Monitoring". A deploy with Capistrano writes the commit into REVISION in the
  # release; a checkout without that file answers with the commit git stands on and no
  # time. The Docker image has neither, so both answers may be nil.
  module Deployment
    class << self
      def commit
        revision_file.exist? ? read(revision_file) : git_head
      end

      # Pin the release at boot. The second acknowledgement covers all
      # writers (including offline workers) and session-preserving pooling.
      def embedding_version
        return @embedding_version if defined?(@embedding_version)

        release = ENV['LALABASE_EMBEDDING_RELEASE']
        @embedding_version = if release&.match?(/\A[a-f0-9]{40}\z/) && release == read(revision_file) &&
                                ENV['LALABASE_EMBEDDING_WRITERS'] == "session:#{release}"
                               release.freeze
                             end
      end

      def deployed_at
        revision_file.mtime.in_time_zone if revision_file.exist?
      end

      private

      def revision_file
        Rails.root.join('REVISION')
      end

      # .git is a directory in a clone and a file in a worktree, which has no HEAD below it.
      def git_head
        head = read(Rails.root.join('.git/HEAD'))
        return head unless head&.start_with?('ref:')

        read(Rails.root.join('.git', head.split.last))
      end

      def read(path)
        path.read.strip.presence if path.file?
      end
    end
  end
end
