# frozen_string_literal: true

# Lets trusted code take part in every change of what a search index is made from.
# Entry point: with, current, join, look_again, pass_on
module Embeddings
  # A vector outlives its source unless somebody removes it in the transaction
  # that changes the source. The writes of the application call no such code by
  # themselves, some of them skip every callback. So the place that writes asks
  # here whether somebody takes part.
  #
  # A standard installation performs no extra statement here. Once the
  # release is installed, an executor session handles ordinary writes and
  # explicitly addressed jobs keep their own session for the block.
  #
  # The models are bound by the concern EmbeddingSource, what hangs on what is
  # in Tree, and one run keeps its books in Session.
  module SourceChanges
    KEY = :embeddings_source_changes

    module_function

    def with(participant)
      previous = ActiveSupport::IsolatedExecutionState[KEY]
      raise ArgumentError, 'not a participant' unless participant.is_a?(Participant)

      ActiveSupport::IsolatedExecutionState[KEY] = Session.new(participant:)
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[KEY] = previous
    end

    class Context < ActiveSupport::CurrentAttributes
      attribute :changes
    end

    # An explicitly addressed job owns its session. Every other source
    # mutation joins the installation barrier, including callback-free SQL.
    def current
      explicit = ActiveSupport::IsolatedExecutionState[KEY]
      return explicit if explicit
      return unless Installation.installed?

      Context.changes ||= Installation.changes
    end

    def addressed? = ActiveSupport::IsolatedExecutionState[KEY].present?

    def writing?(organisation_id)
      addressed? || Installation.managed?(organisation_id)
    end

    # For a transaction that locks rows before it changes one: the lock of the
    # organisation comes first, always.
    def join(organisation_id = ActsAsTenant.current_tenant&.id)
      current&.join(organisation_id)
    end

    # Rows that stay as they are when somebody has their origin read again. Who
    # takes part looks for what is still missing for them, unless that is under
    # way already. Nothing else ever brings back work that was given up.
    def look_again(rows, organisation_id)
      current&.look_again(rows, organisation_id)
    end

    # A repository changed outside: it was connected, somebody pushed, or a
    # person says so. Only the places that know this ask here. Work that merely
    # looks for gaps enqueues the job itself, which then stays what it was.
    # Returns what the queue answered.
    def pass_on(job, repository, **arguments)
      current&.accept(job, repository, arguments) || job.perform_later(repository, **arguments)
    end
  end
end
