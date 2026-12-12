# frozen_string_literal: true

# Removes a person from a conversation (the participants panel of its head).
#
# * Whoever reads the conversation may remove (ConversationPolicy#remove_participant?,
#   asked under the lock of the conversation row), but never the creator
#   (otherwise the last people could leave a conversation nobody sees and
#   nobody may delete) and never themselves (there is no "leave").
# * A person who has no row is refused; a deactivated member, whose row waits
#   for the membership, can be removed.
# * The participation ends through Conversations::EndParticipation, the one step
#   every way out takes: read mark folded into the conversation, row deleted,
#   mute gone, a system entry of ids. The person's inbox row stays stored and
#   drops out by the read rule (A3).
# * The open pages are told after the commit. A page of the removed person asks
#   and gets the 404 of a conversation that does not exist, and leaves; its
#   stream stops at the next signal (Conversations::LiveChannel asks the rule).
#
# Lock order: the conversation row, then the participant row.
module Actors
  class RemoveConversationParticipant < BaseActor
    include ConversationWrite

    # person: the participant to remove.
    def initialize(conversation:, person:, current_user:)
      super()
      @conversation = conversation
      @person = person
      @current_user = current_user
    end

    def record
      @entry
    end

    def perform
      under_conversation_lock(:remove_participant?) do
        refuse!(:creator) if @person.id == @conversation.creator_id
        refuse!(:self) if @person.id == current_user.id

        @entry = Conversations::EndParticipation.call(
          conversation: @conversation, user: @person, author: current_user,
          system_event: ConversationPost::SystemEvents::PARTICIPANT_REMOVED
        )
        refuse!(:not_participant) unless @entry
      end
    end

    private

    def enqueue_jobs
      signal_open_pages(@entry.position)
    end
  end
end
