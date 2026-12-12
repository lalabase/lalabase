# frozen_string_literal: true

require 'rails_helper'

# A read of a conversation against a post into it, on two real connections with
# committed data, in both orders. Both take the conversation row first (FOR NO KEY
# UPDATE), so they run one after the other, and a post that the reader was not shown
# never counts as seen:
#
# * the post first, then the read of the older post: the row stays unread and counts
#   the new post;
# * the read first, then the post: the post brings the read row back.
#
# The first of the two is held inside its transaction until the example releases it;
# the second is watched by the pid of its backend (LockWaits), never timed with a sleep.
RSpec.describe Actors::MarkConversationRead, 'against a post', :ci_guard do
  include ActiveSupport::Testing::TimeHelpers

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
  let(:author) { member }
  let(:reader) { member }
  let(:conversation) do
    create(:conversation, creator: author, title: 'Budget Nord GmbH').tap do |created|
      [author, reader].each { |user| create(:conversation_participant, conversation: created, user: user) }
    end
  end

  def member
    create(:user).tap do |user|
      create(:membership, user: user, organisation: organisation, role: create(:role, organisation: organisation))
    end
  end

  # A post written before the example's race, a second earlier than now so the post of
  # the race lies after it whatever the clock does.
  def earlier_post
    travel_to(1.second.ago) do
      result = Actors::PostToConversation.call(conversation: conversation, params: { body: 'Erster Stand.' },
                                               current_user: author)
      raise "post failed: #{result.errors.inspect}" unless result.success?

      result.resource
    end
  end

  # A run under the tenant (LockWaits#in_thread) that has to succeed; its value
  # is the id of what it wrote.
  def in_thread(name)
    super(name, tenant: organisation) do
      result = yield
      raise "#{name} failed: #{result.errors.inspect}" unless result.success?

      result.resource.id
    end
  end

  def post_in_thread(name)
    in_thread(name) do
      Actors::PostToConversation.call(conversation: Conversation.find(conversation.id),
                                      params: { body: 'Neuer Stand.' }, current_user: author)
    end
  end

  def read_in_thread(name, up_to)
    in_thread(name) do
      described_class.call(conversation: Conversation.find(conversation.id), current_user: reader, up_to: up_to.id)
    end
  end

  def reader_row
    Notification.find_by!(notifiable: conversation, recipient_id: reader.id)
  end

  it 'keeps the row unread when the read of the older post comes after a new post' do
    shown = earlier_post
    expect(reader_row).to have_attributes(state: 'queued', group_count: 1)
    ready = Queue.new
    release = Queue.new
    hold(Notifications::ConversationNotifier, :call, :post, ready, release)

    poster, poster_pid = post_in_thread(:post)
    Timeout.timeout(10) { ready.pop }
    reading, reading_pid = read_in_thread(:read, shown)

    expect(waiting_statement(reading_pid)).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)

    release << true
    finish(poster, reading)
    new_post_id = poster.value
    reading.value

    row = reader_row
    expect(row).to have_attributes(state: 'queued', read_at: nil, group_count: 1)
    expect(row.payload).to include('first_post_id' => new_post_id, 'last_post_id' => new_post_id)
    expect(conversation.conversation_participants.find_by!(user_id: reader.id).last_read_position)
      .to eq(shown.position)
  ensure
    stop([poster, reading], [poster_pid, reading_pid], release)
  end

  it 'brings the row back when the post comes after the read' do
    shown = earlier_post
    expect(reader_row).to have_attributes(state: 'queued', group_count: 1)
    ready = Queue.new
    release = Queue.new
    hold(Notifications::RowEvents, :read_up_to!, :read, ready, release)

    reading, reading_pid = read_in_thread(:read, shown)
    Timeout.timeout(10) { ready.pop }
    poster, poster_pid = post_in_thread(:post)

    expect(waiting_statement(poster_pid)).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)
    expect(reader_row.state).to eq('queued')

    release << true
    finish(reading, poster)
    reading.value
    new_post_id = poster.value

    row = reader_row
    expect(row).to have_attributes(state: 'queued', read_at: nil, group_count: 1, actor_id: author.id)
    expect(row.payload).to eq('first_post_id' => new_post_id, 'last_post_id' => new_post_id,
                              'post_ids' => [new_post_id],
                              'actor_ids' => [author.id])
  ensure
    stop([reading, poster], [reading_pid, poster_pid], release)
  end

  # The same two races with a clock that cannot order the two posts: the new
  # post is stamped with the very instant of the shown one, or with an earlier
  # one (the clock of a second server). The order of a conversation is the
  # position its counter hands out under the row's lock, so the new post is
  # behind the read mark in both, and stays unread.
  {
    'the same instant as' => 0.seconds,
    'an earlier time than' => 90.seconds
  }.each do |clock, behind|
    describe "a new post stamped with #{clock} the post that was shown" do
      let(:shown_at) { Time.zone.local(2026, 11, 30, 10, 0, 0) }

      after { travel_back }

      def shown_post
        travel_to(shown_at)
        result = Actors::PostToConversation.call(conversation: conversation, params: { body: 'Erster Stand.' },
                                                 current_user: author)
        raise "post failed: #{result.errors.inspect}" unless result.success?

        result.resource
      end

      def new_post_of(id)
        ConversationPost.visible_to(reader).find(id)
      end

      it 'keeps the row unread when the read of the shown post comes after the new post' do
        shown = shown_post
        travel_to(shown_at - behind)
        ready = Queue.new
        release = Queue.new
        hold(Notifications::ConversationNotifier, :call, :post, ready, release)

        poster, poster_pid = post_in_thread(:post)
        Timeout.timeout(10) { ready.pop }
        reading, reading_pid = read_in_thread(:read, shown)
        expect(waiting_statement(reading_pid)).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)

        release << true
        finish(poster, reading)
        new_post = new_post_of(poster.value)
        reading.value

        expect(new_post.created_at).to eq(shown_at - behind)
        expect(new_post.position).to eq(shown.position + 1)
        row = reader_row
        expect(row).to have_attributes(state: 'queued', read_at: nil, group_count: 1)
        expect(row.payload).to include('first_post_id' => new_post.id, 'last_post_id' => new_post.id,
                                       'post_ids' => [new_post.id])
        expect(conversation.conversation_participants.find_by!(user_id: reader.id).last_read_position)
          .to eq(shown.position)
      ensure
        stop([poster, reading], [poster_pid, reading_pid], release)
      end

      it 'brings the row back when the new post comes after the read of the shown post' do
        shown = shown_post
        travel_to(shown_at - behind)
        ready = Queue.new
        release = Queue.new
        hold(Notifications::RowEvents, :read_up_to!, :read, ready, release)

        reading, reading_pid = read_in_thread(:read, shown)
        Timeout.timeout(10) { ready.pop }
        poster, poster_pid = post_in_thread(:post)
        expect(waiting_statement(poster_pid)).to match(/FROM "conversations"/).and match(/FOR NO KEY UPDATE/)

        release << true
        finish(reading, poster)
        reading.value
        new_post = new_post_of(poster.value)

        expect(new_post.position).to eq(shown.position + 1)
        row = reader_row
        expect(row).to have_attributes(state: 'queued', read_at: nil, group_count: 1)
        expect(row.payload).to include('first_post_id' => new_post.id, 'last_post_id' => new_post.id,
                                       'post_ids' => [new_post.id])

        # The same read once more, late (a second tab): the new post stays unread.
        described_class.call(conversation: Conversation.find(conversation.id), current_user: reader, up_to: shown.id)
        expect(reader_row).to have_attributes(state: 'queued', group_count: 1)
        expect(reader_row.payload).to include('post_ids' => [new_post.id])
      ensure
        stop([reading, poster], [reading_pid, poster_pid], release)
      end
    end
  end
end
