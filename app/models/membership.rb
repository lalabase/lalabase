# frozen_string_literal: true

# == Schema Information
#
# Table name: memberships
#
#  id              :uuid             not null, primary key
#  active          :boolean          default(TRUE), not null
#  role            :string
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organisation_id :uuid             not null
#  role_id         :uuid
#  user_id         :uuid             not null
#
# Indexes
#
#  index_memberships_on_organisation_id              (organisation_id)
#  index_memberships_on_role_id                      (role_id)
#  index_memberships_on_user_id                      (user_id)
#  index_memberships_on_user_id_and_organisation_id  (user_id,organisation_id) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (role_id => roles.id)
#

class Membership < ApplicationRecord
  # acts_as_tenant(:organisation)

  # Append-only seat history (T16, doc/billing_agentur_konto_plan.md §17.2).
  # Registers its own commit callbacks -- read the concern before adding another
  # one here, it explains why the method names have to stay distinct.
  include SeatEventRecording
  # Removing a member keeps their person row and drops its link.
  include PersonLinkRelease
  include ConversationInvitationRevocation
  # The end of the membership ends the person's conversation participations
  # here; a membership that begins ends what an earlier one left behind.
  include ConversationParticipationRelease

  belongs_to :organisation

  belongs_to :user
  belongs_to :role, optional: true

  # Optional: validations or additional logic
  validates :user_id, uniqueness: { scope: :organisation_id }
  # validates :organisation_id, uniqueness: { scope: :user_id }

  # Validations
  validates :active, inclusion: { in: [true, false] }

  # Scopes
  scope :active, -> { where(active: true) }
  scope :inactive, -> { where(active: false) }

  # Whether the role of a membership takes a seat (Role#billable, the flag
  # Subscriptions::SeatCounter counts by), for the memberships of the
  # organisations that are named: one id, several, or a subquery of ids. The one
  # statement of this rule outside the billing: who may invite a guest
  # (ConversationPolicy#invite_guest?), who can be proposed as a successor
  # (ConversationSuccessions.candidates_in) and who is named "(Gast)"
  # (ConversationGuestsHelper) ask it here. Whether the membership is active is
  # another question: chain .active where it matters.
  #
  # ⚠️ A membership without a role is in neither: it takes no seat, and it is
  # not named a guest.
  scope :in_seat_role, ->(organisation_ids) { in_role_by_seat(organisation_ids, billable: true) }
  scope :in_seatless_role, ->(organisation_ids) { in_role_by_seat(organisation_ids, billable: false) }

  # Membership carries no tenant and Role does: the roles are named by their
  # organisation, never through the tenant of the request, which may be another
  # organisation's (above the organisations there is none).
  scope :in_role_by_seat, lambda { |organisation_ids, billable:|
    roles = ActsAsTenant.without_tenant { Role.where(organisation_id: organisation_ids, billable: billable).select(:id) }
    where(organisation_id: organisation_ids, role_id: roles)
  }

  # Set by a caller that decided the role itself, "no role" included
  # (Actors::AcceptInvitation): the default role is then not filled in.
  attr_accessor :role_decided

  # Callbacks
  after_create :assign_default_role
  # As soon as a user has >=2 ACTIVE orgs, their orgs automatically receive distinct
  # recognition colors without any decision of their own. Fires on CREATE (new membership) AND
  # on the inactive->active transition (reactivation reaches the threshold without a new row) —
  # NOT on deactivation/other updates.
  # committed (not after_create), so that the membership is visible when counting (>=2).
  # ONE after_commit instead of after_create_commit + after_update_commit with the SAME method
  # name: Rails deduplicates commit callbacks by method name -> the second registration
  # would overwrite the first (the create hook would be lost). Idempotent + internally >=2-gated.
  after_commit :assign_org_recognition_colors, on: %i[create update],
                                               if: -> { previously_new_record? || saved_change_to_active?(to: true) }

  # Leaving the organisation ends the time rights on its projects. The project
  # grants themselves survive a removal (a re-invited member finds them again),
  # but the time rights were the grant that outlived every exit, so they go.
  # Deactivation keeps them: it is reversible, and every reader already refuses
  # a deactivated member.
  after_destroy :drop_time_session_permissions

  private

  def drop_time_session_permissions
    project_ids = Project.unscoped.where(organisation_id: organisation_id).select(:id)
    TimeSessionPermission.where(user_id: user_id, project_id: project_ids).delete_all
  end

  # Assign the default role when none was specified
  def assign_default_role
    return if role_decided || role.present?

    # Find or create the default role for the organisation
    default_role = organisation.find_or_create_default_role
    update(role_id: default_role.id) if default_role.present?
  end

  def assign_org_recognition_colors
    user&.org_colors&.ensure_defaults!
  end
end
