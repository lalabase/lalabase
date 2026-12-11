# frozen_string_literal: true

# The namespace of what serves conversations (messages between members of one
# organisation), and the organisations a person may write in.
# Entry point: organisations_for
#
# Conversations are on in every organisation; there is no switch for them. Who
# reads a conversation is a rule of the data, Conversation.visible_to, which
# every door asks through policy_scope(Conversation).
module Conversations
  # The organisations a person may write in above them (the inbox at /inbox: where its
  # old address of the form leads, "In" of the form): their active organisations, by
  # name. Who may write to whom inside one is Conversations::Recipients and
  # ConversationPolicy.
  #
  # reach: the reach of a token (PersonalAccessToken::Reach), handed in by the doors of a
  # token: among those organisations only the ones the token reaches with every project
  # (Organisation.reached_with_every_project; a conversation belongs to no project). A
  # condition of the same statement, so no organisation outside the reach is loaded.
  # nil, the default: a person without a token, nothing is narrowed.
  def self.organisations_for(user, reach: nil)
    return Organisation.none if user.nil?

    organisations = user.active_organisations
    organisations = organisations.reached_with_every_project(reach) if reach
    organisations.order(:name, :id)
  end
end
