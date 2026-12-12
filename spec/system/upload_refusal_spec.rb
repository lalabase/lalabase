# frozen_string_literal: true

require 'rails_helper'

# What:  A comment with one file more than Lalabase::UploadLimits allows is refused in the
#        browser as the request specs describe it: the reason stands in the flash, the
#        composer stays open with the text that was typed, and no comment is written.
# Type:  System spec with headless Chrome, through the real composer and its file field.
#        :ci_guard.
# Why:   The refusal answers a Turbo form with a flash stream and status 422 and relies on
#        Turbo to draw it and leave the form alone. Until 2026-12-07 a failed comment
#        redirected, and its text was gone; only a browser shows that it no longer is.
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

  it 'keeps the composer with its text and names the limit' do
    visit organisation_project_tickets_path(organisation, project, ticket_id: ticket.id)

    composer = "#new-post-composer-#{ticket.id}"
    expect(page).to have_css("#{composer} [data-collapse-target='button']:not(.hidden)", wait: 10)
    within(composer) { click_on 'Kommentar' }

    editor = "#{composer} lexxy-editor[name='post[content]'] .lexxy-editor__content"
    expect(page).to have_css(editor, wait: 10)
    page.execute_script(%(document.querySelector("#{editor}").focus();))
    find(editor).send_keys('Bitte nicht verlieren')
    within(composer) do
      attach_file('post[post_document_files][]', @files, make_visible: true)
      find("button[type='submit']").click
    end

    expected = I18n.t('services.file_uploads.refusals.too_many_files', count: max, chosen: max + 1, locale: :de)
    expect(page).to have_css('#flash', text: expected, wait: 10)
    expect(page).to have_css("#{composer} [data-collapse-target='content']:not(.hidden)")
    expect(page.evaluate_script(%(document.querySelector("#{editor}").innerText))).to include('Bitte nicht verlieren')
    expect(ActsAsTenant.without_tenant { Post.where(ticket_id: ticket.id).count }).to eq(0)
  end
end
