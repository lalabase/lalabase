# frozen_string_literal: true

require 'rails_helper'

# Two runs of EmailDeliveryJob for one notification, on two real connections with
# committed data. They meet when a run is enqueued while another is still on its way:
# Conversations::MailSweepJob hands over a row it took for lost while the first job
# waited in a slow queue, a retry meets the admin's resend. Each run writes a mail log
# of its own, so a lock on that log kept nobody out: both passed the checks and both
# sent.
#
# A run claims the delivery under the lock of the notification row (FOR NO KEY
# UPDATE): it checks, writes its log and marks it as sending in one transaction. The
# second run waits for the lock and then finds the log the first one marked.
#
# The first run is held inside the claim until the example releases it; the second is
# watched by the pid of its backend (LockWaits), never timed with a sleep.
RSpec.describe EmailDeliveryJob, 'run twice at once', :ci_guard, type: :job do
  self.use_transactional_tests = false

  let(:organisation) { create(:organisation) }
  let(:user) { create(:user, organisation: organisation, email: 'reader@example.com') }
  let(:notification) do
    ActsAsTenant.with_tenant(organisation) do
      create(:notification, recipient: user, organisation: organisation, state: 'queued',
                            channel: Notifications::Constants::CHANNEL_EMAIL, event_type: 'ticket_assigned')
    end
  end
  let(:sends) { Queue.new }

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
    stub_mailer
  end

  after do
    Prosopite.resume
    ActsAsTenant.current_tenant = nil
  end

  def stub_mailer
    %i[ticket_assignment generic_notification].each do |action|
      allow(NotificationMailer).to receive(action) do
        mail = Mail.new(to: user.email, from: 'noreply@example.com', subject: 'Zugewiesen', body: 'Text')
        counter = sends
        mail.define_singleton_method(:deliver_now) { counter << true }
        mail
      end
    end
  end

  def deliver_in_thread(name)
    in_thread(name) { described_class.perform_now(notification.id) }
  end

  # Holds the run named `name` right after its mail log was written, until `release`
  # is fed.
  def hold_after_log(name, ready, release)
    hold(EmailLog, :create_for_notification!, name, ready, release)
  end

  it 'sends the mail once' do
    notification
    ready = Queue.new
    release = Queue.new
    hold_after_log(:first, ready, release)

    first, first_pid = deliver_in_thread(:first)
    Timeout.timeout(10) { ready.pop }
    second, second_pid = deliver_in_thread(:second)

    waiting = waiting_statement(second_pid)

    release << true
    values_of(first, second)

    expect(sends.size).to eq(1)
    expect(waiting).to match(/FROM "notifications"/).and match(/FOR NO KEY UPDATE/)
    expect(notification.reload.state).to eq('sent')
    expect(ActsAsTenant.with_tenant(organisation) { EmailLog.where(notification: notification).pluck(:status) })
      .to eq(['sent'])
  ensure
    stop([first, second], [first_pid, second_pid], release)
  end
end
