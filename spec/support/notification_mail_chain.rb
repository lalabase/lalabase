# frozen_string_literal: true

# What:  a project with somebody who writes and somebody who reads, and the way from a write
#        to a delivered notification mail: outbox, fanout, EmailDeliveryJob, and ActionMailer's
#        test delivery at the end.
# Why:   mails asked their notification for readers it does not have and failed at every
#        delivery, while the specs of those mails gave their records the missing readers
#        themselves. A spec about what a notification mail says makes no notification by hand
#        and stubs nothing.
# How:   include_context 'with the chain of a notification mail'. `fan_out` writes the rows,
#        `run_the_chain` also runs the jobs of the rows that leave at once, and `words_of`
#        gives what a reader reads in each part of a mail. `followed_ticket` and
#        `change_tickets` are the ticket the reader follows and the board's write to it.
RSpec.shared_context 'with the chain of a notification mail' do
  let(:organisation) { create(:organisation, name: 'Nord GmbH') }
  let(:project) { create(:project, organisation: organisation, name: 'Regalbau') }
  let(:role) { create(:admin_role, organisation: organisation) }
  let(:writer) { member('Ada', 'Autorin') }
  let(:reader) { member('Ben', 'Leser') }

  around { |example| with_test_queue_adapter { example.run } }

  before do
    Prosopite.pause # the chain walks its rows one by one; these examples read mails
    ActsAsTenant.current_tenant = organisation
    [writer, reader] # both are members before anything happens
  end

  after { ActsAsTenant.current_tenant = nil }

  def member(first_name, last_name)
    create(:user, first_name: first_name, last_name: last_name).tap do |user|
      create(:membership, user: user, organisation: organisation, role: role)
    end
  end

  # A ticket the reader follows. What its creation told is over: no mail of it is left.
  def followed_ticket(title:, **attributes)
    create(:ticket, project: project, organisation: organisation, creator: writer, title: title, **attributes).tap do |ticket|
      NotificationSubscription.system_subscribe(user: reader, item: ticket)
      run_the_chain
      mails.clear
    end
  end

  # The write of the board: one change or several in one go, to one ticket or to several.
  def change_tickets(*changes, tickets: [ticket])
    expect(Actors::ApplyTicketChanges.call(project: project, ticket_ids: tickets.map(&:id), current_user: writer,
                                           changes: changes)).to be_success
  end

  # In the order the events were written, as the queue takes them.
  def fan_out
    OutboxEvent.where(processed_at: nil).order(:created_at).each(&:process!)
  end

  def run_the_chain
    fan_out
    perform_enqueued_jobs(only: EmailDeliveryJob)
  end

  def mails = ActionMailer::Base.deliveries

  # The one mail of the example. A delivery that failed says why.
  def mail
    expect(EmailLog.where(status: 'failed').map { |log| log.metadata['error'] }).to be_empty
    expect(mails.size).to eq(1)
    mails.first
  end

  # The HTML part without its head and foot, and the text part.
  def words_of(mail)
    [Nokogiri::HTML(mail.html_part.decoded).at_css('.content').text.squish, mail.text_part.decoded.squish]
  end

  # Where the button of the HTML part leads.
  def button_address(mail) = Nokogiri::HTML(mail.html_part.decoded).at_css('a.action-button')['href']
end
