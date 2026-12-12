# frozen_string_literal: true

require 'rails_helper'

# Two posts into one conversation at the same time, on two real connections with
# committed data. Every write of a conversation takes the conversation row first
# (FOR NO KEY UPDATE), so the second post waits there, and then sees the row the
# first one wrote: one row per recipient, folded to two.
#
# The first post is held inside its transaction, right after the notifier wrote its
# rows, until the example releases it. The second post is watched by the pid of
# its backend (LockWaits), never timed with a sleep. Without the conversation lock the
# second post would not find the first one's uncommitted row, would write a row of
# its own and fail on the unique index.
RSpec.describe Actors::PostToConversation, 'two posts at once', :ci_guard do
  self.use_transactional_tests = false

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
    ActsAsTenant.current_tenant = organisation
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
    Current.reset
  end

  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:first_author) { member }
  let(:second_author) { member }
  let(:reader) { member }
  let(:conversation) do
    create(:conversation, creator: first_author, title: 'Budget Nord GmbH').tap do |created|
      [first_author, second_author, reader].each do |user|
        create(:conversation_participant, conversation: created, user: user)
      end
    end
  end

  def member
    create(:user).tap do |user|
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
    end
  end

  def post_in_thread(author, name, body)
    in_thread(name, tenant: organisation) do
      result = described_class.call(conversation: Conversation.find(conversation.id), params: { body: body },
                                    current_user: author)
      raise "post #{name} failed: #{result.errors.inspect}" unless result.success?

      result.resource.id
    end
  end

  # Holds run :a after the notifier wrote its rows, inside the transaction of the
  # post, until `release` is fed.
  def hold_run_a(ready, release)
    hold(Notifications::ConversationNotifier, :call, :a, ready, release)
  end

  it 'lets the second post wait on the conversation row and fold into the same row' do
    conversation
    ready = Queue.new
    release = Queue.new
    hold_run_a(ready, release)

    first, first_pid = post_in_thread(first_author, :a, 'Erster Stand.')
    Timeout.timeout(10) { ready.pop }
    second, second_pid = post_in_thread(second_author, :b, 'Zweiter Stand.')

    query = waiting_statement(second_pid)
    expect(query).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)
    expect(Notification.where(notifiable: conversation)).not_to exist

    release << true
    first_id, second_id = values_of(first, second)

    reader_rows = Notification.where(notifiable: conversation, recipient_id: reader.id).to_a
    expect(reader_rows.size).to eq(1)
    expect(reader_rows.first).to have_attributes(group_count: 2, state: 'queued', actor_id: second_author.id)
    expect(reader_rows.first.payload).to eq('first_post_id' => first_id, 'last_post_id' => second_id,
                                            'post_ids' => [first_id, second_id],
                                            'actor_ids' => [first_author.id, second_author.id])
    expect(Notification.where(notifiable: conversation).group(:recipient_id).count)
      .to eq(reader.id => 1, second_author.id => 1, first_author.id => 1)
    expect(Conversation.find(conversation.id).last_post_at)
      .to eq(ConversationPost.visible_to(reader).find(second_id).created_at)
    # The order of the conversation is the order the two committed in.
    expect(ConversationPost.visible_to(reader).in_order.pluck(:id, :position)).to eq([[first_id, 1], [second_id, 2]])
    expect(Conversation.find(conversation.id).last_post_position).to eq(2)
  ensure
    stop([first, second], [first_pid, second_pid], release)
  end

  # The position does not hang on the actor's lock: taking one updates the
  # conversation row, which holds its lock until the transaction ends. Two bare
  # creates, no actor and no lock!, still get their positions in the order they
  # commit: the second waits for the first.
  it 'hands out positions in commit order to writers that never took the lock' do
    conversation
    ready = Queue.new
    release = Queue.new
    bare_post = lambda do |author, name|
      in_thread(name, tenant: organisation) do
        ConversationPost.transaction do
          post = ConversationPost.create!(conversation_id: conversation.id, organisation: organisation, user: author,
                                          content: 'Ohne Sperre.')
          if name == :a
            ready << true
            release.pop
          end
          post.id
        end
      end
    end

    first, first_pid = bare_post.call(first_author, :a)
    Timeout.timeout(10) { ready.pop }
    second, second_pid = bare_post.call(second_author, :b)

    expect(waiting_statement(second_pid)).to match(/UPDATE "conversations" SET last_post_position/)
    expect(ConversationPost.where(conversation_id: conversation.id)).not_to exist

    release << true
    finish(first, second)

    expect(ConversationPost.where(conversation_id: conversation.id).in_order.pluck(:id, :position))
      .to eq([[first.value, 1], [second.value, 2]])
    expect(Conversation.find(conversation.id).last_post_position).to eq(2)
  ensure
    stop([first, second], [first_pid, second_pid], release)
  end
end
