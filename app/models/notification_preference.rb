# frozen_string_literal: true

# The NotificationPreference model controls HOW users are notified.
#
# PURPOSE:
# Every user can configure which notifications they want to receive via which channel.
# Per event type and channel there is a simple toggle: on (immediate) or off (never).
#
# WHY BUILT THIS WAY:
# - Hierarchical system: global → organisation → project → item (more specific = more important)
# - Different channels can have different settings
# - Smart defaults: important things (mentions, assignments) are immediate by default
#
# EXAMPLE:
# User has global email=off, but for project "Website" email=on
# → No e-mails, except for Website updates

# == Schema Information
#
# Table name: notification_preferences
#
#  id              :uuid             not null, primary key
#  channel         :enum             default("in_app"), not null
#  enabled         :boolean          default(TRUE), not null
#  event_type      :enum             not null
#  frequency       :enum             default("daily"), not null
#  scope_type      :string
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organisation_id :uuid
#  scope_id        :uuid
#  user_id         :uuid             not null
#
# Indexes
#
#  idx_pref_lookup                                    (user_id,event_type,channel)
#  idx_pref_uniqueness                                (user_id,organisation_id,scope_type,scope_id,event_type,channel) UNIQUE
#  index_notification_preferences_on_organisation_id  (organisation_id)
#  index_notification_preferences_on_user_id          (user_id)
#
# Foreign Keys
#
#  fk_rails_...  (organisation_id => organisations.id)
#  fk_rails_...  (user_id => users.id)
#
class NotificationPreference < ApplicationRecord
  # Include the module with the constants
  include Notifications::Constants

  # Associations
  belongs_to :user
  belongs_to :organisation, optional: true

  # Dynamic association for scope
  belongs_to :scope, polymorphic: true, optional: true, foreign_type: :scope_type

  # Enums
  # Build the enum map dynamically from the VALID_EVENT_TYPES constant
  enum :event_type, Notifications::Constants::VALID_EVENT_TYPES.index_by(&:to_sym), prefix: true

  enum :channel, {
    in_app: 'in_app',
    email: 'email'
  }, prefix: true

  enum :frequency, {
    immediate: 'immediate',
    daily: 'daily',
    weekly: 'weekly',
    never: 'never'
  }, prefix: true

  # Validations
  validates :user, presence: true
  validates :event_type, presence: true
  validates :channel, presence: true
  validates :frequency, presence: true
  validates :enabled, inclusion: { in: [true, false] }
  validates :event_type, uniqueness: {
    scope: %i[user_id organisation_id scope_type scope_id channel],
    message: :preference_exists
  }

  # Scopes
  scope :enabled, -> { where(enabled: true) }
  scope :disabled, -> { where(enabled: false) }
  scope :global, -> { where(scope_type: nil, scope_id: nil) }
  scope :for_organisation, ->(org) { where(organisation: org) }
  scope :for_scope, ->(scope) { where(scope_type: scope.class.name, scope_id: scope.id) }
  scope :for_project, ->(project) { where(scope_type: 'Project', scope_id: project.id) }
  scope :immediate_delivery, -> { frequency_immediate }

  # Callbacks
  after_create :create_default_preferences, if: :global_preference?

  # Class methods
  class << self
    # The order in which a row decides whether and how an event reaches a person
    # on a channel. The more closely a row names the thing, the stronger it is:
    #
    #   1. the item itself        (a row with the item as its scope)
    #   2. the project of the item (a row with that project as its scope)
    #   3. the organisation       (a row of the organisation without a scope)
    #   4. every organisation     (a row without an organisation and a scope;
    #                              a bounce or an unsubscribe writes one)
    #
    # THE ONE OWNER OF THAT ORDER. `rows` are the rows of ONE person, event and
    # channel, found by the caller its own way; the answer is the first of them
    # in the order, or nil when none stands in the way of the item (the caller
    # then takes .create_default_for). Several rows on one level: .written_last.
    # Three readers go by it:
    #
    #   .resolve_for                   one event for one person, one query
    #   FanoutService#resolve_preference_from_batch
    #                                  the rows a fanout loaded for all recipients
    #   .delivered_without_scope       the table of the settings
    #
    # Until 2026-12-12 each of them wrote the order out for itself. Guard:
    # spec/models/notification_preference_order_spec.rb asks all three the same
    # questions.
    def deciding_row(rows, scope: nil, organisation: nil)
      rows = rows.to_a
      levels = []
      if scope
        levels << ->(row) { row.scope_type == scope.class.name && row.scope_id == scope.id }
        project_id = scope.project_id if scope.respond_to?(:project) && scope.project
        levels << ->(row) { row.scope_type == 'Project' && row.scope_id == project_id } if project_id
      end
      levels << ->(row) { row.without_scope? && row.organisation_id == organisation.id } if organisation
      levels << ->(row) { row.global_preference? }

      levels.each do |level|
        found = written_last(rows.select(&level))
        return found if found
      end
      nil
    end

    # Which of several rows on ONE level counts: the one written last. The
    # unique index takes a NULL for distinct, so two rows without an item can
    # stand for one person, event and channel (two saves in the same moment each
    # insert one). The readers decide by this row and the write of the settings
    # changes this row (Notifications::UpdatePreferencesService), so the page
    # shows what is delivered and a save changes what the page shows. Until
    # 2026-12-12 the readers took whichever row the database handed out first
    # and the write the last. The id only settles two rows of one instant.
    def written_last(rows)
      rows.max_by { |row| [row.updated_at.to_f, row.id.to_s] }
    end

    # The row that decides one event for one person on one channel, or a default
    # that is not saved (on, at once) when no row stands in its way. The order is
    # .deciding_row. The organisation is the item's; without an item, the one of
    # the request (the tenant), and outside a request none: then only the
    # person's row for every organisation can decide.
    def resolve_for(user:, event_type:, channel:, scope: nil)
      organisation = scope.respond_to?(:organisation) ? scope.organisation : ActsAsTenant.current_tenant
      rows = where(user: user, event_type: event_type, channel: channel)

      deciding_row(rows, scope: scope, organisation: organisation) ||
        create_default_for(user: user, event_type: event_type, channel: channel)
    end

    # Whether each event reaches a person on each channel where no item is named:
    # what the table of the settings shows for an organisation. One read of the
    # rows, the order of .deciding_row, and a row that is on but never delivered
    # (frequency 'never', held back by Notifications::Suppressor) counts as off.
    # Answers { event_type => { channel => true or false } } for what was asked,
    # in the order it was asked. Saves nothing.
    def delivered_without_scope(user:, organisation:, event_types:, channels:)
      rows = global.where(user: user, organisation_id: [organisation.id, nil])
                   .group_by { |row| [row.event_type, row.channel] }

      event_types.index_with do |event_type|
        channels.index_with do |channel|
          row = deciding_row(rows.fetch([event_type, channel], []), organisation: organisation) ||
                create_default_for(user: user, event_type: event_type, channel: channel)
          row.should_deliver_now?
        end
      end
    end

    def create_default_for(user:, event_type:, channel:)
      new(
        user: user,
        event_type: event_type,
        channel: channel,
        frequency: 'immediate',
        enabled: true
      )
    end

    def default_frequency_for(_event_type, _channel)
      'immediate'
    end
  end

  # Instance methods
  def should_deliver_now?
    enabled? && !frequency_never?
  end

  # A row that names no item and no project: it stands for an organisation, or
  # (without one) for every organisation of the person.
  def without_scope?
    scope_type.nil? && scope_id.nil?
  end

  def global_preference?
    without_scope? && organisation_id.nil?
  end

  private

  def create_default_preferences
    # When creating a global preference, consider creating org/project specific ones
    # This is handled by a service object to avoid callback hell
  end
end
