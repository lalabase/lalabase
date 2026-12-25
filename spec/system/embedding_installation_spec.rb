# frozen_string_literal: true

require_relative '../services/embeddings/lifecycle/operations_support'

RSpec.describe Embeddings::Lifecycle, 'customer review with a verified access', :ci_guard, type: :system do
  include ChatWire
  include_context 'verified operations'

  before do |example|
    allow_any_instance_of(Net::HTTP).to receive(:connect).and_wrap_original do |connect|
      raise 'Unexpected external request' unless %w[127.0.0.1 localhost ::1].include?(connect.receiver.address)

      connect.call
    end
    allow(described_class::Release).to receive(:installed?).and_return(true)
    allow(described_class::Release).to receive(:call).and_return(true)
    first_activation unless example.metadata[:first_approval]
    create(:project_capability, project:, description: 'example text')
    clear_enqueued_jobs
  end

  def label(key)
    I18n.t("views.organisations.ai_overview.model_change.#{key}")
  end

  def toggle_details
    control = find_field(label('summary.details'), type: 'checkbox')
    control.send_keys(:space)
  end

  def expect_offer_unchanged(token)
    expect(all('input[name="offer_token"]', visible: :all).map(&:value)).to eq([token])
    expect(page).to have_button(label('check.confirm_button'), count: 1)
    expect(page).to have_no_css('form input[name="search_details"]', visible: :all)
  end

  context 'during the first native build', :first_approval do
    include_context 'native access', 'openai'

    %i[de en].each do |language|
      it "shows the actual reader before activation in both views in #{language}" do
        admin.update!(language_preference: language.to_s)
        space = Embeddings::EnsureSpace.call(organisation: org)
        org.update_column(:active_embedding_space_id, space.id)
        permit
        start_build
        destination = publish('text-embedding-3-small')
        sign_in admin
        I18n.with_locale(language) do
          visit confirm_package_organisation_ai_settings_path(org, ai_package_id: destination.id)
          2.times do
            expect(page).to have_css('[data-model-side="today"]', text: space.embedding_model)
            expect(page).to have_css('[data-model-order]', text: package.embedding_model)
            toggle_details
          end
          expect(wire.calls).to be_empty
        end
      end
    end
  end

  %i[de en].each do |language|
    it "explains the initial migration before a package change in #{language}", :first_approval do
      admin.update!(language_preference: language.to_s)
      destination = publish('another')
      sign_in admin
      I18n.with_locale(language) do
        visit confirm_package_organisation_ai_settings_path(org, ai_package_id: destination.id)
        expect(page).to have_css('[data-model-check="cutover"]', text: label('check.before_cutover'))
        expect(page).to have_no_css('input[name="selection_token"]', visible: :all)
        org.update_columns(ai_package_id: nil, ai_package_tier_key: nil, embedding_access_token: nil)
        visit confirm_package_organisation_ai_settings_path(org, ai_package_id: destination.id)
        expect(page).to have_css('[data-model-check="initial"]', text: label('check.first_package'))
        expect(page).to have_css('input[name="selection_token"]', visible: :all)
        expect(wire.calls).to be_empty
      end
    end

    it "keeps account changes, privacy differences and a quota stop visible in the summary in #{language}" do
      admin.update!(language_preference: language.to_s)
      other = create(
        :ai_credential, :openai_compatible, :eu_company,
        region: 'eu', access_token: wire.key('other'),
        embedding_cost_per_1m_cents: 2, included_in_quota: true, api_base: credential.api_base
      )
      destination = publish('another', access: other, binding: SecureRandom.uuid)
      access = run_action(:inspect_access, credential_id: other.id)
      run_action(:declare, **access, tokens_per_input: 1000)
      create(:ai_credential_contract, ai_credential: other, training_usage: 'used')
      org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
      sign_in admin
      I18n.with_locale(language) do
        visit confirm_package_organisation_ai_settings_path(org, ai_package_id: destination.id)
        expect(page).to have_unchecked_field(label('summary.details'))
        expect(page).to have_no_css('[data-shared-recipient]', wait: 0)
        expect(page).to have_css('[data-model-side]', text: 'vectors.example.com', count: 2)
        expect(page).to have_text(label('check.changes.recipient'))
        expect(page).to have_text(I18n.t('views.organisations.ai_settings.packages.training_notes.used'))
        expect(page).to have_css('[data-model-quota="exhausted"]')
        expect(page).to have_no_button(label('check.confirm_button'))
        toggle_details
        expect(page).to have_text(label('stamp.dims'))
        expect(page).to have_no_button(label('check.confirm_button'))
        expect(live.resolve.order).to be_nil
        expect(wire.calls).to be_empty
      end
    end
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
        expect(page).to have_unchecked_field(label('summary.details'))
        expect(card).to have_no_css('ul', wait: 0)
        expect(card).to have_text(label('summary.terms_unknown'))
        unspecified = I18n.t('views.organisations.ai_settings.packages.training_usages.unspecified')
        expect(card).to have_no_text(unspecified, wait: 0)
        toggle_details
        expect(card).to have_css('ul')
        expect(card).to have_text(unspecified)
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        toggle_details
        card.click_link(label('card_link'))
        expect(page).to have_css('[data-model-price="credits"]', text: label('check.price_limit'))
        expect(page).to have_text(label('check.search_during'))
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        expect(page).to have_unchecked_field(label('summary.details'))
        expect(page).to have_css('[data-model-side="candidate"]', text: 'vendor/new-model')
        expect(page).to have_css('[data-shared-recipient]', text: 'vectors.example.com')
        expect(page).to have_css('[data-model-side="today"]', text: 'first')
        expect(page).to have_text(label('summary.terms_unknown'))
        expect(page).to have_no_text(label('stamp.dims'), wait: 0)
        expect(page).to have_text(label('check.verdicts.approvable'))
        expect(page).to have_css('[data-model-price]', text: /1 Credit/i)
        expect(page).to have_css('[data-model-quota="within"]', text: /200 Credits/i)
        token = find('input[name="offer_token"]', visible: :all).value
        expect_offer_unchanged(token)
        toggle_details
        expect(page).to have_text(label('stamp.dims'))
        expect(page).to have_css('[data-model-side="candidate"]', text: 'vectors.example.com')
        expect(page).to have_css('[data-model-side="today"]', text: 'vectors.example.com')
        expect(page).to have_text(label('check.price_basis'))
        expect(page).to have_text(label('check.legal_heading'))
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        expect_offer_unchanged(token)
        toggle_details
        expect(page).to have_no_text(label('stamp.dims'), wait: 0)
        expect_offer_unchanged(token)
        click_button label('check.confirm_button')
        expect(page).to have_css('[data-model-change="approved"]', text: 'vendor/new-model')
        visit organisation_ai_sync_status_path(org)
        expect(page).to have_css('[data-generation-state="approved"]', text: 'vendor/new-model')
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        expect(page).to have_unchecked_field(label('summary.details'))
        expect(page).to have_text(label('summary.waiting'))
        expect(page).to have_css('[data-model-role="active"]', text: /0 .*1/)
        expect(page).to have_no_css('[data-overview-figure]', wait: 0)
        toggle_details
        expect(page).to have_css('[data-overview-figure]', count: 6)
        expect(page).to have_css('[data-model-role="approved"]', text: '1536')
        expect(page.evaluate_script('document.documentElement.scrollWidth')).to be <= width
        toggle_details
        expect(page).to have_no_css('[data-overview-figure]', wait: 0)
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
