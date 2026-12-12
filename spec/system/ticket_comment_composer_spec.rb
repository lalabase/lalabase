# frozen_string_literal: true

require 'rails_helper'

# What:  The comment composer on a ticket: opens via the "Kommentar" button, saving a
#        comment closes it again and the next opening starts with an empty editor.
# Type:  System spec with headless Chrome (bug report 24.08.2026). Runs by hand:
#        spec/system is not in the CI list.
# Why:   Saving left the filled form standing (nothing ever re-rendered or hid the
#        collapse block); the fix streams a fresh composer from posts#create. Only a
#        real browser sees the collapse/reveal interplay.
RSpec.describe 'Ticket comment composer', type: :system do
  before { Prosopite.pause }
  after { Prosopite.resume }

  around do |example|
    adapter_was = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    example.run
  ensure
    ActiveJob::Base.queue_adapter = adapter_was
  end

  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let!(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) } }
  let!(:ticket) do
    ActsAsTenant.with_tenant(organisation) do
      create(:ticket, project: project, organisation: organisation, creator: user, title: 'Fallbeschreibung', content: '<div>x</div>')
    end
  end

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation), active: true)
    end
    login_as(user, scope: :user)
  end

  it 'saves a comment, closes the composer and opens empty the next time' do
    visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id)

    composer = "#new-post-composer-#{ticket.id}"
    expect(page).to have_css("#{composer} [data-collapse-target='button']:not(.hidden)", wait: 10)
    within(composer) { click_on 'Kommentar' }

    editor = "#{composer} lexxy-editor[name='post[content]'] .lexxy-editor__content"
    expect(page).to have_css(editor, wait: 10)
    page.execute_script(<<~JS)
      const content = document.querySelector("#{editor}");
      content.focus();
    JS
    find(editor).send_keys('Erster Kommentar')
    within(composer) { find("button[type='submit']").click }

    # The comment lands in the timeline...
    expect(page).to have_content('Erster Kommentar', wait: 10)
    # ...and the composer is closed again: button visible, form hidden.
    expect(page).to have_css("#{composer} [data-collapse-target='button']:not(.hidden)", wait: 10)
    expect(page).to have_no_css("#{composer} [data-collapse-target='content']:not(.hidden)")

    # Opening again starts empty, the saved text is not still sitting in the editor.
    within(composer) { click_on 'Kommentar' }
    expect(page).to have_css(editor, wait: 10)
    expect(page.evaluate_script(%(document.querySelector("#{editor}").innerText))).not_to include('Erster Kommentar')
  end

  # Bug report 2026-12-12: the closed line looks like a field and is a button. The click hid it
  # and opened the editor without the cursor, so what was typed next went nowhere. The keys go to
  # whatever has the focus: an example that focuses the editor itself cannot see this.
  it 'puts the cursor into the editor it opens, so the next key already writes' do
    visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id)

    composer = "#new-post-composer-#{ticket.id}"
    expect(page).to have_css("#{composer} [data-collapse-target='button']:not(.hidden)", wait: 10)
    within(composer) { click_on 'Kommentar' }

    editor = "#{composer} lexxy-editor[name='post[content]'] .lexxy-editor__content"
    expect(page).to have_css("#{editor}:focus", wait: 10)
    page.driver.browser.action.send_keys('Sofort getippt').perform
    expect(page).to have_css(editor, text: 'Sofort getippt')
  end

  # The line stands at the foot of a long ticket, and the card it opens is several times its height:
  # it opened below the edge, with "Senden" out of sight (on a phone also behind the bottom bar).
  describe 'the opened card stands in the picture as a whole' do
    let!(:ticket) do
      ActsAsTenant.with_tenant(organisation) do
        create(:ticket, project: project, organisation: organisation, creator: user, title: 'Langer Fall',
                        content: '<div>Eine Zeile, die den Verlauf nach unten schiebt.</div>' * 60)
      end
    end

    def open_composer_at_the_foot
      composer = "#new-post-composer-#{ticket.id}"
      closed_line = "#{composer} [data-collapse-target='button']"
      # The timeline loads once somebody scrolls to it, and the line shows after it. A page that
      # is still drawing itself loses the scroll, so this scrolls until the line is there.
      10.times do
        page.execute_script("document.getElementById('posts-container-#{ticket.id}')?.scrollIntoView()")
        break if page.has_css?("#{closed_line}:not(.hidden)", wait: 1)
      end
      expect(page).to have_css("#{closed_line}:not(.hidden)")
      page.execute_script("document.querySelector(\"#{closed_line}\").scrollIntoView({ block: 'end' })")
      within(composer) { click_on 'Kommentar' }
      expect(page).to have_css("#{composer} .lexxy-editor__content:focus", wait: 10)
      "#{composer} .post-composer__card"
    end

    # What the reader sees at the last line of the card, where "Senden" stands: the card itself,
    # not the edge of the lane and not a bar above it.
    def foot_of_card_seen?(card)
      page.evaluate_script(<<~JS)
        (() => {
          const card = document.querySelector("#{card}");
          const box = card.getBoundingClientRect();
          return card.contains(document.elementFromPoint(box.left + box.width / 2, box.bottom - 4));
        })()
      JS
    end

    it 'in the lane beside the list' do
      visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id)
      expect(foot_of_card_seen?(open_composer_at_the_foot)).to be(true)
    end

    it 'above the bottom bar of a phone' do
      page.current_window.resize_to(500, 800)
      visit organisation_project_ticket_path(organisation, project, ticket)
      expect(page).to have_css('.mobile-bottom-bar')
      expect(foot_of_card_seen?(open_composer_at_the_foot)).to be(true)
    end
  end
end
