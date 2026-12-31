# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Notifications::FanoutService, 'simplified ticket notifications' do
  let(:organisation) { create(:organisation) }
  let(:project) { create(:project, organisation: organisation) }
  let(:creator) { create(:user) }
  let(:watcher) { create(:user) }
  let(:actor) { create(:user) }
  let(:ticket) { create(:ticket, project: project, creator: creator) }

  let(:admin_role) { create(:admin_role, organisation: organisation) }

  before do
    ActsAsTenant.current_tenant = organisation
    Current.user = actor

    create(:membership, user: creator, organisation: organisation, role: admin_role, active: true)
    create(:membership, user: watcher, organisation: organisation, role: admin_role, active: true)
    create(:membership, user: actor, organisation: organisation, role: admin_role, active: true)

    # Watcher manually subscribes to ticket
    NotificationSubscription.create!(user: watcher, subscribable: ticket, mode: 'follow')
  end

  # =========================================================================
  # Helpers
  # =========================================================================

  def create_outbox_event(activity)
    create(:outbox_event,
           organisation: organisation,
           activity: activity,
           event_type: Notifications::Constants.derive_event_type(activity.key, activity.action),
           payload: activity.parameters || {})
  end

  def run_fanout(activity)
    outbox_event = create_outbox_event(activity)
    # Pause N+1 detection - fanout internals trigger Prosopite
    Prosopite.pause
    result = described_class.new(outbox_event).call
    Prosopite.resume
    result
  end

  def notifications_for(user, channel: 'in_app')
    Notification.where(recipient: user, notifiable: ticket, channel: channel)
  end

  # =========================================================================
  # Subscriber gets notifications
  # =========================================================================

  describe 'subscriber receives notifications' do
    it 'receives notification for ticket comment' do
      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(watcher)).to exist
    end

    # Posts::MarkRead decides a row that carries post ids by those ids. So the
    # row of one single comment must carry the id of its post, not only a group.
    it 'writes the id of the post into the in-app row of a single comment' do
      post_record = create(:post, organisation: organisation, ticket: ticket, user: actor)
      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor,
                        secondary: post_record)
      run_fanout(activity)

      in_app = notifications_for(watcher).sole
      expect(in_app).to have_attributes(event_type: 'ticket_commented', group_count: 1)
      expect(in_app.payload['post_ids']).to eq([post_record.id])
    end

    it 'retains every post id when comments are grouped' do
      first_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      second_post = create(:post, organisation: organisation, ticket: ticket, user: actor)

      # One moment for both: the windows of the groups are fixed, and one can end between two calls.
      at = Time.current
      [first_post, second_post].each do |post_record|
        activity = create(:activity, :post_added,
                          organisation: organisation, trackable: ticket, actor: actor,
                          secondary: post_record, created_at: at)
        run_fanout(activity)
      end

      in_app = notifications_for(watcher).sole
      emails = notifications_for(watcher, channel: 'email')

      expect(in_app.payload['post_ids']).to contain_exactly(first_post.id, second_post.id)
      expect(emails.count).to eq(2)
      expect(emails.flat_map { |notification| notification.payload['post_ids'] })
        .to contain_exactly(first_post.id, second_post.id)
    end

    it 'keeps a sent email immutable when a later comment is grouped' do
      first_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      first_activity = create(:activity, :post_added,
                              organisation: organisation, trackable: ticket, actor: actor,
                              secondary: first_post)
      run_fanout(first_activity)
      sent_email = notifications_for(watcher, channel: 'email').sole
      sent_email.update!(state: :sent, sent_at: Time.current)

      second_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      second_activity = create(:activity, :post_added,
                               organisation: organisation, trackable: ticket, actor: actor,
                               secondary: second_post)
      run_fanout(second_activity)

      expect(sent_email.reload.payload['post_ids']).to contain_exactly(first_post.id)
      expect(notifications_for(watcher, channel: 'email').count).to eq(2)
      expect(notifications_for(watcher, channel: 'email').where.not(id: sent_email.id).sole.payload['post_ids'])
        .to contain_exactly(second_post.id)
    end

    it 'pairs the latest comment with its author when different authors are grouped' do
      second_author = create(:user)
      at = Time.current
      [actor, second_author].each_with_index do |author, index|
        post_record = create(:post, organisation: organisation, ticket: ticket, user: author)
        activity = create(:activity, :post_added, organisation: organisation,
                                                  trackable: ticket, actor: author, secondary: post_record,
                                                  created_at: at, parameters: { post_excerpt: "Comment #{index + 1}" })
        expect(run_fanout(activity)[:success]).to be true
      end

      notification = notifications_for(watcher).sole
      expect(notification.payload.dig('parameters', 'post_excerpt')).to eq('Comment 2')
      expect(notification.actor).to eq(second_author)
      expect(notification.payload['actor_ids']).to contain_exactly(actor.id, second_author.id)
    end

    it 'keeps a legacy unread comment separate from a newly acknowledged post' do
      old_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      new_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      activity = create(:activity, :post_added, organisation: organisation,
                                                trackable: ticket, actor: actor, secondary: new_post)
      legacy = create(:notification, :ticket_commented,
                      organisation: organisation, recipient: watcher, actor: actor,
                      notifiable: ticket, project: project, created_at: Time.current,
                      group_key: Notifications::GroupKeyBuilder.new(activity, watcher).build,
                      payload: { 'activity_id' => SecureRandom.uuid })
      create(:post_read, organisation: organisation, post: new_post, user: watcher)

      expect(run_fanout(activity)[:success]).to be true

      expect(legacy.reload).to be_unread
      expect(legacy.group_count).to eq(1)
      expect(PostRead.where(post: old_post, user: watcher)).not_to exist
      expect(notifications_for(watcher).where.not(id: legacy.id).sole).to be_state_read
    end

    it 'reconciles existing receipts even when a grouped post has been deleted' do
      deleted_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      post_record = create(:post, organisation: organisation, ticket: ticket, user: actor)
      activity = create(:activity, :post_added, organisation: organisation,
                                                trackable: ticket, actor: actor, secondary: post_record)
      notification = create(:notification, :ticket_commented,
                            organisation: organisation, recipient: watcher, actor: actor,
                            notifiable: ticket, project: project, created_at: Time.current,
                            group_key: Notifications::GroupKeyBuilder.new(activity, watcher).build,
                            payload: { 'post_ids' => [deleted_post.id] })
      deleted_post.destroy!
      create(:post_read, organisation: organisation, post: post_record, user: watcher)

      expect(run_fanout(activity)[:success]).to be true

      expect(notification.reload).to be_state_read
    end

    it 'does not recreate an unread in-app notification after the post was acknowledged' do
      post_record = create(:post, organisation: organisation, ticket: ticket, user: actor)
      create(:post_read, organisation: organisation, post: post_record, user: watcher)
      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor,
                        secondary: post_record)

      run_fanout(activity)

      expect(notifications_for(watcher).sole).to be_state_read
      expect(notifications_for(watcher, channel: 'email').sole).to be_unread
    end

    # The one exception to the arrival rule (Notifications::RowEvents header): a row
    # written late for a comment its reader had already acknowledged is read at once
    # and was never news, so it stands where a row written in time would stand. Until
    # 2026-11-27 it stood at the moment it was written, on top of every list that
    # shows read rows and under today.
    it 'stands a row it writes late and reads at once at the time of its event' do
      post_record = create(:post, organisation: organisation, ticket: ticket, user: actor)
      create(:post_read, organisation: organisation, post: post_record, user: watcher)
      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor,
                        secondary: post_record, created_at: 2.hours.ago)

      run_fanout(activity)

      row = notifications_for(watcher).sole
      expect(row).to be_state_read
      expect(row.happened_at).to be_within(1.second).of(activity.created_at)
      expect(row.last_event_at).to be_within(1.second).of(activity.created_at)
      expect(row.read_attribute(:happened_at)).to eq(row.last_event_at)
    end

    it 'keeps a row it writes late and leaves unread at its arrival' do
      post_record = create(:post, organisation: organisation, ticket: ticket, user: actor)
      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor,
                        secondary: post_record, created_at: 2.hours.ago)

      run_fanout(activity)

      row = notifications_for(watcher).sole
      expect(row).to be_unread
      expect(row.last_event_at).to be > 1.minute.ago
    end

    # A row that stood in the list unread (its only post deleted since) and is read
    # when a late, acknowledged comment folds in never moves back below where it
    # stood: the exception holds for a row written in that same fanout only.
    it 'never moves a row back that stood in the list before a late fold reads it' do
      deleted_post = create(:post, organisation: organisation, ticket: ticket, user: actor)
      post_record = create(:post, organisation: organisation, ticket: ticket, user: actor)
      activity = create(:activity, :post_added, organisation: organisation, trackable: ticket,
                                                actor: actor, secondary: post_record, created_at: 4.minutes.ago)
      stood_at = 1.minute.ago
      row = create(:notification, :ticket_commented,
                   organisation: organisation, recipient: watcher, actor: actor,
                   notifiable: ticket, project: project, created_at: 3.minutes.ago,
                   first_event_at: 3.minutes.ago, happened_at: 3.minutes.ago, last_event_at: stood_at,
                   group_key: Notifications::GroupKeyBuilder.new(activity, watcher).build,
                   payload: { 'post_ids' => [deleted_post.id] })
      deleted_post.destroy!
      create(:post_read, organisation: organisation, post: post_record, user: watcher)

      expect(run_fanout(activity)[:success]).to be true

      row.reload
      expect(row).to be_state_read
      expect(row.group_count).to eq(2)
      expect(row.last_event_at).to be >= stood_at
    end

    it 'receives notification for ticket status change' do
      activity = create(:activity, :status_changed,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(watcher)).to exist
    end

    it 'creates both in_app and email notifications' do
      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(watcher, channel: 'in_app')).to exist
      expect(notifications_for(watcher, channel: 'email')).to exist
    end
  end

  # =========================================================================
  # Self-action suppression
  # =========================================================================

  describe 'self-action suppression' do
    it 'does NOT notify the actor' do
      # Actor is also a subscriber
      NotificationSubscription.find_or_create_by(user: actor, subscribable: ticket, mode: 'follow')

      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(actor)).not_to exist
    end
  end

  # =========================================================================
  # Event-type user settings
  # =========================================================================

  describe 'user event-type settings' do
    it 'does NOT notify when comment notifications disabled' do
      watcher.notification_settings.update('on_comment' => false)

      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(watcher)).not_to exist
    end

    it 'does NOT notify when status_change notifications disabled' do
      watcher.notification_settings.update('on_status_change' => false)

      activity = create(:activity, :status_changed,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(watcher)).not_to exist
    end

    it 'still notifies for assignments even when other settings disabled' do
      watcher.notification_settings.update(
        'on_comment' => false,
        'on_status_change' => false,
        'on_priority_change' => false
      )

      activity = create(:activity, :assigned,
                        organisation: organisation, trackable: ticket, actor: actor,
                        parameters: { 'assignee_id' => watcher.id, 'assignee_name' => watcher.full_name })
      run_fanout(activity)

      expect(notifications_for(watcher)).to exist
    end
  end

  # =========================================================================
  # The mail beside the notification
  # =========================================================================

  # A ticket is asked about twice: the switches above say whether a person is told at all, a row
  # of NotificationPreference whether a mail comes along. The order of the rows is
  # NotificationPreference.deciding_row (spec/models/notification_preference_order_spec.rb);
  # here it is that the fanout of a ticket asks for it at all.
  describe 'the mail beside the notification' do
    def row(organisation: nil, **attributes)
      NotificationPreference.create!({ user: watcher, organisation: organisation, event_type: 'ticket_commented',
                                       channel: 'email', enabled: true, frequency: 'immediate' }.merge(attributes))
    end

    # The channels a comment reached the watcher on.
    def channels_after_a_comment
      expect(run_fanout(create(:activity, :post_added, organisation: organisation, trackable: ticket, actor: actor))[:success])
        .to be(true)
      Notification.where(recipient: watcher, notifiable: ticket).pluck(:channel)
    end

    it 'comes along where no row stands' do
      expect(channels_after_a_comment).to contain_exactly('in_app', 'email')
    end

    # What a bounce or a complaint writes (EmailLog#disable_all_email_notifications!).
    it 'stays out where the row for every organisation is off' do
      row(enabled: false, frequency: 'never')

      expect(channels_after_a_comment).to eq(['in_app'])
    end

    it 'goes by the row of this organisation before the one for every organisation' do
      row(enabled: false, frequency: 'never')
      row(organisation: organisation)

      expect(channels_after_a_comment).to contain_exactly('in_app', 'email')
    end

    it 'stays out where a row is on and never delivered' do
      row(organisation: organisation, frequency: 'never')

      expect(channels_after_a_comment).to eq(['in_app'])
    end

    it 'is not held back by a row of another organisation, of another event or of the list' do
      row(organisation: create(:organisation), enabled: false)
      row(organisation: organisation, event_type: 'ticket_assigned', enabled: false)
      row(organisation: organisation, channel: 'in_app', enabled: false)

      expect(channels_after_a_comment).to contain_exactly('in_app', 'email')
    end

    it 'asks for the rows of all recipients at once' do
      Prosopite.pause # two more followers, written one after the other
      2.times do
        follower = create(:user)
        create(:membership, user: follower, organisation: organisation, role: admin_role, active: true)
        NotificationSubscription.create!(user: follower, subscribable: ticket, mode: 'follow')
      end
      row(organisation: organisation, enabled: false)

      statements = capture_sql { channels_after_a_comment }

      expect(Notification.where(notifiable: ticket, channel: 'email').count).to eq(3) # the creator and the two
      expect(statements.grep(/FROM "notification_preferences"/).size).to eq(1)
    end
  end

  # =========================================================================
  # Non-subscriber exclusion
  # =========================================================================

  describe 'non-subscriber exclusion' do
    it 'does NOT notify a user without subscription' do
      outsider = create(:user)
      create(:membership, user: outsider, organisation: organisation, role: admin_role, active: true)

      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(Notification.where(recipient: outsider, notifiable: ticket)).not_to exist
    end
  end

  # =========================================================================
  # Muted subscriber
  # =========================================================================

  describe 'muted subscriber' do
    it 'does NOT notify when subscription is muted' do
      sub = NotificationSubscription.find_by(user: watcher, subscribable: ticket)
      sub.update!(mode: 'mute')

      activity = create(:activity, :post_added,
                        organisation: organisation, trackable: ticket, actor: actor)
      run_fanout(activity)

      expect(notifications_for(watcher)).not_to exist
    end
  end

  # =========================================================================
  # Assignment target
  # =========================================================================

  describe 'assignment target' do
    it 'notifies the assigned user even without prior subscription' do
      new_user = create(:user)
      create(:membership, user: new_user, organisation: organisation, role: admin_role, active: true)

      activity = create(:activity, :assigned,
                        organisation: organisation, trackable: ticket, actor: actor,
                        secondary: new_user,
                        parameters: { 'assignee_id' => new_user.id, 'assignee_name' => new_user.full_name })
      run_fanout(activity)

      expect(Notification.where(recipient: new_user, notifiable: ticket)).to exist
    end
  end

  # =========================================================================
  # Unassignment target
  # =========================================================================

  describe 'unassignment target' do
    it 'notifies the unassigned user' do
      unassigned_user = create(:user)
      create(:membership, user: unassigned_user, organisation: organisation, role: admin_role, active: true)
      NotificationSubscription.create!(user: unassigned_user, subscribable: ticket, mode: 'follow')

      activity = create(:activity,
                        organisation: organisation, trackable: ticket, actor: actor,
                        action: 'unassigned', key: 'ticket.unassigned',
                        parameters: { 'unassignee_id' => unassigned_user.id, 'unassignee_name' => unassigned_user.full_name })
      run_fanout(activity)

      expect(Notification.where(recipient: unassigned_user, notifiable: ticket)).to exist
    end
  end
end
