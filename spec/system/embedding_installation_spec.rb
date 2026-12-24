# frozen_string_literal: true

require_relative '../services/embeddings/lifecycle/operations_support'

RSpec.describe Embeddings::Lifecycle, 'customer review with a verified access', :ci_guard, type: :system do
  include ChatWire
  include_context 'verified operations'

  before do
    allow_any_instance_of(Net::HTTP).to receive(:connect).and_wrap_original do |connect|
      raise 'Unexpected external request' unless %w[127.0.0.1 localhost ::1].include?(connect.receiver.address)

      connect.call
    end
    allow(described_class::Release).to receive(:installed?).and_return(true)
    allow(described_class::Release).to receive(:call).and_return(true)
    first_activation
    create(:project_capability, project:, description: 'example text')
    clear_enqueued_jobs
  end

  def label(key)
    I18n.t("views.organisations.ai_overview.model_change.#{key}")
  end

  %i[de en].product([[390, 844], [1440, 900]]).each do |language, (width, height)|
    it "separates confirmation from the start in #{language} at #{width} pixels" do
      admin.update!(language_preference: language.to_s)
      destination = publish('vendor/new-model')
      destination.update_column(:name, 'VeryLongName' * 7)
      sign_in admin
      I18n.with_locale(language) do
        page.driver.browser.execute_cdp('Emulation.setDeviceMetricsOverride', width:, height:, deviceScaleFactor: 1, mobile: width < 1024)
        visit organisation_ai_settings_path(org, package_mode: 'packages', provider_scope: 'any', processing_scope: 'any')
        card = find("[data-package-card='#{destination.id}']")
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        card.click_link(label('card_link'))
        expect(page).to have_css('[data-model-price="credits"]', text: label('check.price_limit'))
        expect(page).to have_text(label('check.search_during'))
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        click_button label('check.confirm_button')
        expect(page).to have_css('[data-model-change="approved"]', text: 'vendor/new-model')
        visit organisation_ai_sync_status_path(org)
        expect(page).to have_css('[data-generation-state="approved"]', text: 'vendor/new-model')
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        expect(live.resolve.order).to have_attributes(state: 'approved', attempt: 0)
        expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
        expect(messages_for_job).to be_empty
        expect(wire.calls).to be_empty
      end
    ensure
      page.driver.browser.execute_cdp('Emulation.clearDeviceMetricsOverride')
    end
  end
end
