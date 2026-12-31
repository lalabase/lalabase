# frozen_string_literal: true

require 'rails_helper'

# What:  which mails a ticket saved in its form sends, with a file and without one: from the
#        request of the form to the delivery.
# Why:   the form saves the ticket and then stores its files, which touches the ticket again. The
#        history took that for a second edit: a new ticket with a file and an assignee sent three
#        mails instead of one, a changed status with a file two.
# How:   real requests, then outbox, fanout and EmailDeliveryJob
#        (spec/support/notification_mail_chain.rb).
RSpec.describe 'The mails of a ticket saved in its form', type: :request do
  include_context 'with the chain of a notification mail'

  before do
    { 'status' => %w[open wip], 'priority' => %w[low high] }.each do |name, values|
      create(:ticket_attribute_definition, project: project, name: name, field_type: 'select',
                                           options: { 'allowed_values' => values.map { |value| { 'value' => value, 'labels' => { 'de' => value } } } })
    end
    sign_in writer
  end

  def file = Rack::Test::UploadedFile.new(StringIO.new('Maße des Regals'), 'text/plain', original_filename: 'masse.txt')

  # Sends the form and lets everything it caused happen.
  def save(verb, path, fields, files)
    public_send(verb, path, params: { ticket: fields.merge(files.any? ? { ticket_document_files: files } : {}) })
    expect(response).to have_http_status(:redirect).or have_http_status(:ok)
    ActsAsTenant.current_tenant = organisation
    run_the_chain
  end

  { 'without a file' => 0, 'with a file' => 1, 'with two files' => 2 }.each do |name, count|
    it "tells the assignee of a new ticket #{name} once" do
      save(:post, organisation_project_tickets_path(organisation, project),
           { title: 'Regal wackelt', body: 'Bitte ansehen', assignee_ids: [reader.id],
             custom_attributes: { status: 'open', priority: 'low' } }, Array.new(count) { file })

      expect(Ticket.sole.ticket_documents.count).to eq(count)
      expect(mail).to have_attributes(to: [reader.email], subject: 'Ticket zugewiesen: Regal wackelt')
    end

    it "tells a follower of a ticket saved #{name} once that its status changed" do
      ticket = create(:ticket, project: project, organisation: organisation, creator: writer, title: 'Regal wackelt',
                               custom_attributes: { 'status' => 'open', 'priority' => 'low' })
      NotificationSubscription.system_subscribe(user: reader, item: ticket)
      run_the_chain
      mails.clear

      save(:patch, organisation_project_ticket_path(organisation, project, ticket),
           { title: 'Regal wackelt', custom_attributes: { status: 'wip', priority: 'low' } }, Array.new(count) { file })

      expect(ticket.ticket_documents.count).to eq(count)
      expect(mail).to have_attributes(to: [reader.email], subject: 'Status geändert: Regal wackelt')
      expect(ticket.activities.where.not(action: 'created').pluck(:action)).to eq(['status_changed'])
    end
  end
end
