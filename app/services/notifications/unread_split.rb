# frozen_string_literal: true

# The two unread numbers of an organisation's navigation for one person: the
# notifications (what happens in the system) and the messages (what people
# wrote to them: one per conversation with something unread, never one per
# post). The ONE place that says which counting rule stands where, so the
# sidebar, the bottom bar of a phone and every answer or broadcast that writes
# the numbers again cannot disagree.
#
# The inbox rule is cut in two (Notification.notifications_unread,
# Notification.messages_unread), by the rows Inbox::ListedElsewhere takes out of
# the lists of the notifications: the number at "Mitteilungen" counts what those
# lists show (spec/services/inbox/listed_elsewhere_spec.rb holds the two together).
# The two numbers add up to Notification.inbox_unread
# (User#unread_notifications_count), which keeps meaning both: the organisation
# switcher and the cockpit count that.
#
# Who gets a row is the rule of the data (Notification.readable); this object
# adds none. It is asked under the tenant of the organisation, like the inbox
# rule itself. Nobody or no organisation: zeros.
#
# Entry point: call
module Notifications
  class UnreadSplit
    # Plain integers: a broadcast hands them to a job that renders later.
    Counts = Data.define(:notifications, :messages) do
      def total
        notifications + messages
      end

      # The two numbers under names that say what they are. App code reads
      # these: there `something.notifications` is the name of an association,
      # and the guard of the inbox rule
      # (spec/architecture/notification_read_guard_spec.rb) takes it for a
      # read of rows.
      def notifications_count
        notifications
      end

      def messages_count
        messages
      end

      # The locals of notifications/_unread_count_streams, the one owner of the
      # streams that write the two numbers into a page.
      def stream_locals
        { unread_count: notifications, messages_count: messages }
      end
    end

    NONE = Counts.new(notifications: 0, messages: 0)

    def self.call(user:, organisation:)
      new(user: user, organisation: organisation).call
    end

    def initialize(user:, organisation:)
      @user = user
      @organisation = organisation
    end

    def call
      return NONE if @user.nil? || @organisation.nil?

      Counts.new(notifications: Notification.notifications_unread(@user, @organisation).count,
                 messages: Notification.messages_unread(@user, @organisation).count)
    end
  end
end
