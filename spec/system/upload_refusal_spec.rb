# frozen_string_literal: true

require 'rails_helper'

# What:  A comment with one file more than Lalabase::UploadLimits allows is refused in the
#        browser as the request specs describe it: the reason stands in the flash, the
#        composer stays open with the text that was typed, and no comment is written. The
#        next try takes the reason away with it, and so does its cross, which no file name
#        pushes out of the message. The form of a ticket asks before it closes with what
#        was refused.
#        A ticket over the limit of a whole request keeps its form, and the reason stands
#        in front of it, on a desk and on a phone.
# Type:  System spec with headless Chrome, through the real composer and its file field.
#        :ci_guard.
# Why:   The refusal answers a Turbo form with a flash stream and status 422 and relies on
#        Turbo to draw it and leave the form alone. Until 2026-12-07 a failed comment
#        redirected, and its text was gone; only a browser shows that it no longer is.
#        The form of a ticket is a layer over the whole page: until 2026-12-12 it lay on
#        top of the flash, and a person who saved too much saw nothing happen.
RSpec.describe 'A refused upload in the browser', :ci_guard, type: :system do
  before { Prosopite.pause }
  after { Prosopite.resume }

  let(:organisation) { create(:organisation) }
  let(:user) { create(:user) }
  let!(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) } }
  let!(:ticket) do
    ActsAsTenant.with_tenant(organisation) do
      create(:ticket, project: project, organisation: organisation, creator: user, title: 'Fallbeschreibung', content: '<div>x</div>')
    end
  end
  let(:max) { Lalabase::UploadLimits::MAX_FILES_PER_REQUEST[:post] }

  before do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: create(:admin_role, organisation: organisation), active: true)
    end
    login_as(user, scope: :user)
  end

  around do |example|
    Dir.mktmpdir('upload-refusal') do |directory|
      @files = Array.new(Lalabase::UploadLimits::MAX_FILES_PER_REQUEST[:post] + 1) do |index|
        File.join(directory, "teil-#{index + 1}.txt").tap { |path| File.write(path, 'x') }
      end
      example.run
    end
  end

  let(:composer) { "#new-post-composer-#{ticket.id}" }
  let(:editor) { "#{composer} lexxy-editor[name='post[content]'] .lexxy-editor__content" }

  def send_comment_with(files, **query)
    visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id, **query)
    expect(page).to have_css("#{composer} [data-collapse-target='button']:not(.hidden)", wait: 10)
    within(composer) { click_on 'Kommentar' }

    expect(page).to have_css(editor, wait: 10)
    page.execute_script(%(document.querySelector("#{editor}").focus();))
    find(editor).send_keys('Bitte nicht verlieren')
    within(composer) do
      attach_file('post[post_document_files][]', files, make_visible: true)
      find("button[type='submit']").click
    end
  end

  it 'keeps the composer with its text and names the limit' do
    send_comment_with(@files)

    expected = I18n.t('services.file_uploads.refusals.too_many_files', count: max, chosen: max + 1, locale: :de)
    expect(page).to have_css('#flash', text: expected, wait: 10)
    expect(page).to have_css("#{composer} [data-collapse-target='content']:not(.hidden)")
    expect(page.evaluate_script(%(document.querySelector("#{editor}").innerText))).to include('Bitte nicht verlieren')
    expect(ActsAsTenant.without_tenant { Post.where(ticket_id: ticket.id).count }).to eq(0)

    # The same form sent twice within half a second counts as a double click
    # (lib/duplicate_request_guard.js); nobody chooses another file that fast.
    sleep 0.6
    within(composer) do
      attach_file('post[post_document_files][]', @files.first, make_visible: true)
      find("button[type='submit']").click
    end
    expect(page).to have_css("#posts-container-#{ticket.id}", text: 'Bitte nicht verlieren', wait: 10)
    expect(page).to have_no_css('#flash', text: expected, wait: 5)
  end

  it 'asks before the form of a ticket closes with what was refused' do
    open_ticket_form
    attach_file('ticket[ticket_document_files][]', @files, make_visible: true)
    find('.writing-surface button[type="submit"]').click
    expect(page).to have_css('.writing-surface__errors', text: 'Höchstens 20 Dateien', wait: 10)

    dismiss_confirm(I18n.t('views.organisations.tickets.writing_surface.unsaved_changes', locale: :de)) do
      find('.writing-surface__actions button[type="button"]').click
    end
    expect(find('.writing-surface input[name="ticket[title]"]').value).to eq('Bitte nicht verlieren')
  end

  def open_ticket_form(**query)
    visit organisation_project_tickets_path(organisation, project, **query)
    wait_for_stimulus('body', 'turbo-cache')
    find('a[href*="/tickets/new"][data-turbo-frame="writing_surface"]', match: :first).click
    find('.writing-surface input[name="ticket[title]"]', wait: 10).send_keys('Bitte nicht verlieren')
  end

  # How many points of a grid over the flash show the flash itself, and what else lies on top.
  def flash_seen
    page.evaluate_script(<<~JS)
      (() => {
        const flash = document.querySelector('#flash [data-controller="neo-flash"]')
        const box = flash.getBoundingClientRect()
        const hits = []
        for (let x = 1; x < 8; x++) for (let y = 1; y < 4; y++) {
          hits.push(document.elementFromPoint(box.left + box.width * x / 8, box.top + box.height * y / 4))
        }
        return { points: hits.length, seen: hits.filter(hit => flash.contains(hit)).length,
                 above: [...new Set(hits.filter(hit => !flash.contains(hit)).map(hit => hit && hit.className))] }
      })()
    JS
  end

  # A window of headless Chrome stops at 500 pixels: the width of a phone is emulated.
  def with_screen(width, height, phone:)
    return yield page.current_window.resize_to(width, height) unless phone

    browser = page.driver.browser
    browser.execute_cdp('Emulation.setDeviceMetricsOverride', width: width, height: height, deviceScaleFactor: 1, mobile: true)
    yield
  ensure
    browser&.execute_cdp('Emulation.clearDeviceMetricsOverride')
    browser&.execute_cdp('Emulation.setTouchEmulationEnabled', enabled: false)
  end

  # The whole message is inside its box, the box is inside the window, and the cross is on top.
  def flash_fits
    page.evaluate_script(<<~JS)
      (() => {
        const flash = document.querySelector('#flash [data-controller="neo-flash"]');
        const [box, text, cross] = [flash, flash.querySelector('p'), flash.querySelector('button')].map((part) => part.getBoundingClientRect());
        const hit = document.elementFromPoint((cross.left + cross.right) / 2, (cross.top + cross.bottom) / 2);
        return { window: box.left >= 0 && box.right <= window.innerWidth,
                 text: text.right <= cross.left && flash.querySelector('p').scrollWidth <= Math.ceil(text.width),
                 cross: cross.right <= box.right && flash.querySelector('button').contains(hit) };
      })()
    JS
  end

  { 'a desk' => [1400, 900, false], 'a phone' => [390, 844, true] }.each do |screen, (width, height, phone)|
    it "can be closed on #{screen}, however long the name of the file is that it names" do
      stub_const('Lalabase::UploadLimits::MAX_FILE_BYTES', 10)
      name = "#{'Protokoll_Kundentermin_' * 5}final.pdf"
      long = File.join(File.dirname(@files.first), name).tap { |path| File.write(path, 'x' * 11) }

      with_screen(width, height, phone: phone) do
        send_comment_with(long, viewport: phone ? 'mobile' : 'desktop')
        expect(page).to have_css('#flash [data-controller="neo-flash"]', text: name, visible: :all, wait: 10)
        expect(flash_fits).to eq('window' => true, 'text' => true, 'cross' => true)

        find('#flash [data-controller="neo-flash"] button').click
        expect(page).to have_no_css('#flash [data-controller="neo-flash"]', wait: 5)
      end
    end

    it "shows the limit of a whole request in front of the form of a ticket on #{screen}" do
      # A form without a file is refused as too large already: no body of 116 MB is sent.
      allow_any_instance_of(Lalabase::UploadBodyLimit).to receive(:refusal_reason) do |_middleware, env|
        :body_too_large if env['REQUEST_METHOD'] == 'POST'
      end

      with_screen(width, height, phone: phone) do
        open_ticket_form(viewport: phone ? 'mobile' : 'desktop')
        find('.writing-surface button[type="submit"]').click

        expect(page).to have_css('#flash [data-controller="neo-flash"]', text: '116 MB', visible: :all, wait: 10)
        expect(page.evaluate_script('window.innerWidth')).to eq(width)
        expect(flash_seen).to eq('points' => 21, 'seen' => 21, 'above' => [])
        expect(find('.writing-surface input[name="ticket[title]"]').value).to eq('Bitte nicht verlieren')
        expect(ActsAsTenant.without_tenant { Ticket.where(title: 'Bitte nicht verlieren') }).to be_empty
      end
    end
  end
end
