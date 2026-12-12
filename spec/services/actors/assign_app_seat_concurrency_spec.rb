# frozen_string_literal: true

require 'rails_helper'

# What: two people hand out the last app seat of an account at the same moment.
# Why: each counts the seats that are taken and then writes its own. Without the lock
#   on the row of the account both count none, both write, and the account holds two
#   seats where one was booked: the number would hold only for people who click
#   slowly. Real commits and two connections, so the second one really waits: it is
#   watched in pg_stat_activity (LockWaits), never timed with a sleep.
RSpec.describe Actors::AssignAppSeat, :app_seats, :ci_guard do
  self.use_transactional_tests = false

  before do
    DatabaseCleaner.clean
    DatabaseCleaner.strategy = :truncation
    DatabaseCleaner.start
    Prosopite.pause
  end

  after { Prosopite.resume }

  def assign(account_id, person_id, by_id)
    described_class.call(account: Account.find(account_id), person: User.find(person_id), current_user: User.find(by_id))
  end

  it 'writes exactly one seat when two assignments race for the last one' do
    account = create(:account)
    organisation = create(:organisation, account: account)
    owner = owner_of(account)
    admin = account_admin(organisation)
    first_person = paid_member(organisation)
    second_person = paid_member(organisation)
    book_seats(account, seats: 1)

    # The first assignment has read the contract under the lock and holds its
    # transaction open until the second is seen waiting for that lock. Without
    # the lock the second never waits: it counts no seat and writes its own.
    held = Queue.new
    release = Queue.new
    hold(AppSeats::Contract, :standing_for, :first, held, release)

    first, = in_thread(:first) { assign(account.id, first_person.id, owner.id) }
    Timeout.timeout(10) { held.pop }
    second, second_pid = in_thread(:second) { assign(account.id, second_person.id, admin.id) }

    expect(waiting_for_lock?(second_pid)).to be(true)
    release << true
    results = [first, second].map { |thread| thread.join(15)&.value }

    expect(results.map(&:success?)).to eq([true, false])
    expect(results.last.code).to eq(:no_seat_left)
    expect(AppSeat.where(account: account).pluck(:user_id)).to eq([first_person.id])
    expect(AppSeats::Event.where(account_id: account.id).count).to eq(1)
  ensure
    stop([first, second], [second_pid], release)
  end

  # An erasure releases the seats of the account it erases. A seat given while it
  # runs, after that step and before its commit, would belong to an account nobody
  # can look up any more: taken for good. The assignment takes the shared erasure
  # lock of the person first, so it waits and then finds nobody to give a seat to.
  it 'gives no seat into a running erasure of the person' do
    account = create(:account)
    organisation = create(:organisation, account: account)
    owner = owner_of(account)
    person = paid_member(organisation)
    book_seats(account, seats: 1)

    # Held at its first lock, the exclusive one: the erasure asks again on its
    # way (PersonLinkRelease takes the shared lock of the same person).
    held = Queue.new
    release = Queue.new
    hold(PersonalDataErasure, :lock_account, :erasure, held, release)

    erasure, = in_thread(:erasure, tenant: organisation) { User.find(person.id).soft_delete_and_anonymize! }
    Timeout.timeout(10) { held.pop }
    assignment, assignment_pid = in_thread(:assignment) { assign(account.id, person.id, owner.id) }

    expect(waiting_for_lock?(assignment_pid)).to be(true)
    release << true
    erasure.join(15)
    result = assignment.join(15)&.value

    expect(result).not_to be_success
    expect(AppSeat.where(user_id: person.id)).to be_empty
  ensure
    stop([erasure, assignment], [assignment_pid], release)
  end
end
