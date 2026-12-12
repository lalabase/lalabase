# frozen_string_literal: true

# Accepts or declines a successor proposed for a conversation
# (ConversationSuccessorProposal), on the notice above the reply field of the
# person who is alone in it.
#
# * Under the lock of the conversation row: the person reads the conversation
#   and is alone in it (ConversationPolicy#decide_successor?), and the proposal
#   is the open one of this conversation with this id and still stands
#   (#successor_proposal_for), locked. A proposal that was
#   replaced, decided or is gone refuses; so does one that does not stand any
#   more.
# * Accept: the step every way in takes (Conversations::BeginParticipation),
#   as "+ Person" takes it: the entry `successor_joined` (user: who agreed,
#   subject_user: the candidate, second_user: who proposed), the participant
#   row with added_by who agreed and the read mark at the entry, and the live
#   signal after the commit. A candidate who has a participant row is refused,
#   and nothing of this write stays. The proposal is accepted first: the new
#   participant row ends the open proposals of its conversation
#   (ConversationParticipant), and this one is decided by then.
# * Decline: the proposal is declined. No entry, no signal, nobody is told. The
#   row stays, so the same candidate is not proposed here again.
#
# Lock order: the conversation row, the participant rows, the proposal row,
# then the newcomer's notification row.
module Actors
  class DecideConversationSuccessor < BaseActor
    include ConversationWrite

    DECISIONS = %i[accept decline].freeze

    def initialize(conversation:, proposal_id:, decision:, current_user:)
      super()
      @conversation = conversation
      @proposal_id = proposal_id
      @decision = decision.to_sym
      @current_user = current_user
    end

    def record
      @entry
    end

    def perform
      raise ArgumentError, "unknown decision: #{@decision}" unless DECISIONS.include?(@decision)

      under_conversation_lock(:read?) do
        refuse!(:not_alone) unless ConversationPolicy.new(current_user, @conversation).decide_successor?

        proposal = locked_proposal || refuse!(:proposal_gone)
        @decision == :accept ? accept(proposal) : decline(proposal)
      end
    end

    private

    # The open proposal with this id, if it is the one the person may decide
    # now. Asked through #successor_proposal_for, the rule the notice draws by.
    def locked_proposal
      standing = @conversation.successor_proposal_for(current_user, alone: true)
      return nil unless standing && standing.id == @proposal_id.to_s.downcase

      @conversation.conversation_successor_proposals.undecided.lock('FOR NO KEY UPDATE').find_by(id: standing.id)
    end

    def accept(proposal)
      decide!(proposal, ConversationSuccessorProposal::ACCEPTED)
      @entry = Conversations::BeginParticipation.call(
        conversation: @conversation, user: proposal.candidate, author: current_user, added_by_id: current_user.id,
        second_user_id: proposal.proposed_by_id, system_event: ConversationPost::SystemEvents::SUCCESSOR_JOINED
      ) || refuse!(:already_participant)
    end

    def decline(proposal)
      decide!(proposal, ConversationSuccessorProposal::DECLINED)
    end

    def decide!(proposal, decision)
      proposal.update!(decision: decision, decided_by: current_user, decided_at: Time.current)
    end

    def enqueue_jobs
      signal_open_pages(@entry.position) if @entry
    end
  end
end
