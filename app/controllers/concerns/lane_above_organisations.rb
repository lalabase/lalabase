# frozen_string_literal: true

# The lane of a page above the organisations: what the two pages that hold a lane of an
# organisation there share (the inbox, AllInboxesController, and the conversations,
# AllConversationsController). Such a page runs without a tenant and has no
# organisation; its lane shows something of ONE organisation, so the request that
# draws the lane takes that organisation for its own, for as long as it draws.
#
# It includes InboxLane and finds the organisation of a conversation the lane names
# among the person's organisations (#conversation_lane_organisation).
module LaneAboveOrganisations
  extend ActiveSupport::Concern
  include InboxLane

  private

  # The organisation in which the person reads the conversation ?conversation= names.
  # Found through the read rule, per organisation under its own tenant
  # (Conversations::Locate): a conversation the person does not read names nothing.
  def conversation_lane_organisation
    Conversations::Locate.call(user: current_user, id: params[:conversation])
  end

  # The organisation of the lane as the current one of this request, for its
  # tenant, the policies (they decide by the tenant of the thread) and the three
  # readers in the partials of an organisation (@current_organisation,
  # current_organisation, Current.organisation). Set before anything builds the view
  # context, and put back afterwards, also when the lane raises. The session keeps
  # its organisation.
  def in_lane_organisation(organisation)
    saved = [@current_organisation, @current_membership, Current.organisation]
    ActsAsTenant.with_tenant(organisation) do
      @current_organisation = organisation
      @current_membership = current_user.active_memberships.find_by(organisation: organisation)
      Current.organisation = organisation
      yield
    end
  ensure
    @current_organisation, @current_membership, Current.organisation = saved
  end
end
