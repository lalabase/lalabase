# frozen_string_literal: true

# Begins one person's participation in one conversation that exists: the ONE
# step every way in takes (being added, Actors::AddConversationParticipant;
# joining as a proposed successor, Actors::DecideConversationSuccessor;
# accepting an invitation sent for the conversation,
# Conversations::JoinByInvitation). The way out is its mirror
# (Conversations::EndParticipation). Until 2026-12-12 each way in wrote these
# four things for itself.
#
# * A system entry says who came in and by whose doing: ids, no names
#   (ConversationPost). `author` wrote it, `user` is the person it is about;
#   a way in that has them names a second person (who proposed a successor) and
#   the invitation that was accepted. It is no message and notifies nobody.
# * The conversation moves in the list to the entry (#advance_last_post_at!).
# * The participant row, `added_by_id` as the way in knows it (the adder, who
#   agreed, who sent the invitation). The read mark stands at the entry: the
#   person reads everything written so far and starts with nothing unread.
# * An inbox row the person kept from an earlier participation is marked read
#   (Conversations::ReadLeftRow), so it does not come back with posts from
#   before in its count.
#
# Somebody who takes part already gets no second row and no entry: the answer
# is nil, and the caller says what that means (a refusal for an add, nothing
# for an invitation).
#
# The caller holds the lock of the conversation row (FOR NO KEY UPDATE) inside
# its transaction, under the tenant of the conversation, and has decided that
# this person may come in. This writes the post, then the participant row, then
# locks the person's notification row: the order of every write of a
# conversation. A participant row that is new ends the open successor proposals
# of its conversation (ConversationParticipant): a caller that decides one
# decides it before it calls. Returns the entry; the caller signals the open
# pages with its position after the commit (Conversations::LiveSignal).
#
# Not for the start of a conversation (Actors::StartConversation): its first
# rows come with the conversation, without an entry.
#
# Entry point: call
module Conversations
  class BeginParticipation
    def self.call(conversation:, user:, system_event:, author:, added_by_id:, second_user_id: nil, invitation: nil)
      new(conversation: conversation, user: user, system_event: system_event, author: author,
          added_by_id: added_by_id, second_user_id: second_user_id, invitation: invitation).call
    end

    def initialize(conversation:, user:, system_event:, author:, added_by_id:, second_user_id:, invitation:)
      @conversation = conversation
      @user = user
      @system_event = system_event
      @author = author
      @added_by_id = added_by_id
      @second_user_id = second_user_id
      @invitation = invitation
    end

    def call
      return if @conversation.conversation_participants.exists?(user_id: @user.id)

      entry = write_entry
      @conversation.advance_last_post_at!(entry)
      @conversation.conversation_participants.create!(
        organisation: @conversation.organisation, user: @user, added_by_id: @added_by_id,
        last_read_position: entry.position
      )
      Conversations::ReadLeftRow.call(conversation: @conversation, user: @user)
      entry
    end

    private

    def write_entry
      @conversation.conversation_posts.create!(
        organisation: @conversation.organisation, user: @author, subject_user: @user,
        second_user_id: @second_user_id, invitation: @invitation,
        kind: ConversationPost::SYSTEM, system_event: @system_event, origin: 'web'
      )
    end
  end
end
