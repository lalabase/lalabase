# frozen_string_literal: true

require 'rails_helper'

# What:  the mail about an assignment, in both of its parts, to the person who was assigned and
#        to somebody who only follows the ticket.
# Why:   the text part said "assigned you" to everybody who got the mail. The HTML part names the
#        person, so a follower read two different things, depending on the program.
# How:   the assignment goes through the actor of the board, the outbox, the fanout and
#        EmailDeliveryJob to the delivery (spec/support/notification_mail_chain.rb).
RSpec.describe 'The mail about an assignment', type: :mailer do
  include_context 'with the chain of a notification mail'

  let(:colleague) { member('Cleo', 'Kollegin') }
  let(:ticket) { create(:ticket, project: project, organisation: organisation, creator: writer, title: 'Regal wackelt') }

  before do
    colleague
    NotificationSubscription.system_subscribe(user: reader, item: ticket)
    run_the_chain
    mails.clear
  end

  def assign(person)
    expect(Actors::ApplyTicketChanges.call(project: project, ticket_ids: [ticket.id], current_user: writer,
                                           changes: [{ 'field' => 'assignees', 'add' => [person.id] }])).to be_success
    run_the_chain
  end

  def mail_to(person) = mails.find { |sent| sent.to == [person.email] }

  { 'de' => { subject: 'Ticket zugewiesen: Regal wackelt', html: 'Ada Autorin hat Cleo Kollegin dem Ticket Regal wackelt zugewiesen.',
              text: 'Ada Autorin hat Cleo Kollegin dem Ticket „Regal wackelt“ zugewiesen.' },
    'en' => { subject: 'Ticket assigned: Regal wackelt', html: 'Ada Autorin assigned Cleo Kollegin to ticket Regal wackelt.',
              text: 'Ada Autorin assigned Cleo Kollegin to ticket "Regal wackelt".' } }.each do |language, expected|
    it "names in #{language} who was assigned, in both parts, to that person and to a follower" do
      [reader, colleague].each { |person| person.update!(language_preference: language) }

      assign(colleague)

      expect(mails.flat_map(&:to)).to contain_exactly(reader.email, colleague.email)
      [reader, colleague].each do |person|
        html, text = words_of(mail_to(person))
        expect(mail_to(person).subject).to eq(expected[:subject])
        expect(html).to include(expected[:html])
        expect(text).to include(expected[:text])
      end
    end
  end
end
