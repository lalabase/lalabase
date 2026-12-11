# frozen_string_literal: true

require 'rails_helper'

# What:  the open overview of an organisation draws its widgets again when the person comes back
#        to it after a while (overview_refresh_controller), in a real browser against the real
#        answer of the server.
# Type:  System spec (Chrome).
# Why:   Only a browser shows that the controller is wired to the page, that the answer of the
#        real server holds the body it looks for, and that it replaces that body and leaves the
#        page head (the gear, the help) as it stood. When it asks and which answer it draws: the
#        JS specs (spec/javascript/lib/overview_refresh.test.js and
#        spec/javascript/controllers/overview_refresh_controller.test.js); what the server
#        answers: spec/requests/organisations/overview_refresh_spec.rb.
RSpec.describe 'The open overview draws its widgets again', type: :system do
  let(:organisation) { create(:organisation) }
  let(:reader) { create(:user) }
  let(:colleague) { create(:user) }
  let(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation, name: 'Projekt Alpha') } }
  let(:body) { '#overview [data-overview-refresh-target~="body"]' }

  before do
    Prosopite.pause
    switch_conversations(on: false)
    ActsAsTenant.current_tenant = organisation
    make_token_owner_a_member(reader, organisation, projects: [project])
    make_token_owner_a_member(colleague, organisation, projects: [project])
    page.driver.browser.manage.window.resize_to(1400, 900)
    sign_in reader
  end

  after do
    ActsAsTenant.current_tenant = nil
    Prosopite.resume
  end

  # Assigned to the reader and due today: a row of "Heute".
  def assign(title)
    ActsAsTenant.with_tenant(organisation) do
      create(:ticket, project: project, organisation: organisation, creator: colleague, title: title).tap do |ticket|
        ticket.assignees << reader
        ticket.update_columns(custom_attributes: ticket.custom_attributes.merge('due_date' => Date.current.iso8601))
      end
    end
  end

  def look_away_and_back
    page.execute_script(<<~JS)
      window.overviewSpecHidden = true
      Object.defineProperty(document, 'visibilityState', { configurable: true, get: () => (window.overviewSpecHidden ? 'hidden' : 'visible') })
      document.dispatchEvent(new Event('visibilitychange'))
      window.overviewSpecHidden = false
      document.dispatchEvent(new Event('visibilitychange'))
    JS
  end

  # The widgets on the page were drawn a while ago.
  def age_the_widgets
    page.execute_script(<<~JS)
      document.querySelector(#{body.to_json}).setAttribute('data-overview-drawn-at', String(Date.now() - 10 * 60 * 1000))
    JS
  end

  def asked = page.evaluate_script("document.getElementById('overview').getAttribute('data-overview-refresh-asked')")

  it 'draws a ticket assigned meanwhile once the person comes back after a while, below the head it keeps' do
    visit organisation_root_path(organisation)
    wait_for_stimulus('#overview', 'overview-refresh')
    expect(page).to have_css(body, text: I18n.t('overview.today.empty'))
    # A mark on the gear of the page head: the same element after the redraw.
    page.execute_script("document.querySelector('#overview a[href$=\"/overview_configuration/edit\"]').dataset.specKept = '1'")
    assign('Neu zugewiesen')

    look_away_and_back
    expect(asked).to be_nil
    expect(page).to have_no_css(body, text: 'Neu zugewiesen')

    age_the_widgets
    look_away_and_back

    expect(page).to have_css(body, text: 'Neu zugewiesen')
    expect(page).to have_no_css(body, text: I18n.t('overview.today.empty'))
    expect(asked).to eq('1')
    expect(page).to have_css('#overview [data-spec-kept="1"]')
  end
end
