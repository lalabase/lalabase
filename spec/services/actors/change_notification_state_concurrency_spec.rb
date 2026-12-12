# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Actors::ChangeNotificationState, 'concurrent sibling actions', type: :service do
  self.use_transactional_tests = false

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
  end

  after { Prosopite.resume }

  it 'serializes actions on different members of the same bundle without deadlocking' do
    organisation = create(:organisation)
    user = create(:user)
    ActsAsTenant.current_tenant = organisation
    project = create(:project, organisation: organisation)
    make_token_owner_a_member(user, organisation, projects: [project])
    ticket = create(:ticket, project: project)
    rows = Array.new(2) do
      create(:notification, recipient: user, organisation: organisation, project: project,
                            notifiable: ticket, channel: 'in_app', state: :delivered)
    end
    held = Queue.new
    release = Queue.new
    allow(rows.first).to receive(:archive!).and_wrap_original do |original|
      original.call
      held << true
      release.pop
    end

    first, first_pid = in_thread(organisation) do
      described_class.call(notification: rows.first, change: 'archive', current_user: user)
    end
    Timeout.timeout(10) { held.pop }
    second, second_pid = in_thread(organisation) do
      described_class.call(notification: rows.last, change: 'archive', current_user: user)
    end
    expect(waiting_for_lock?(second_pid)).to be(true)
    release << true
    results = Timeout.timeout(10) { [first.value, second.value] }

    expect(results.grep(Exception)).to be_empty
    expect(results).to all(be_success)
    expect(rows.map { |row| row.reload.state }).to eq(%w[archived archived])
  ensure
    stop([first, second], [first_pid, second_pid], release)
  end

  # A run under the tenant (LockWaits#in_thread). A deadlock is the answer of the
  # thread, so the example names it.
  def in_thread(organisation, &)
    super(tenant: organisation, answering: ActiveRecord::Deadlocked, &)
  end
end
