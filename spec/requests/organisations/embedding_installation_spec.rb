# frozen_string_literal: true

require_relative '../../services/embeddings/lifecycle/operations_support'

RSpec.describe Embeddings::Lifecycle, 'installed settings', type: :request, ci_guard: true, chat_wire: true, real_transactions: true do
  include_context 'verified operations'

  before do |example|
    allow(described_class::Release).to receive(:installed?).and_return(true)
    allow(described_class::Release).to receive(:call).and_return(true)
    first_activation unless example.metadata[:first_approval]
    sign_in admin
  end

  def page
    expect(response).to have_http_status(:ok)
    Capybara.string(response.body)
  end

  def confirm(selected, **params)
    next_operation
    post select_package_organisation_ai_settings_path(org), params: params.merge(ai_package_id: selected&.id.to_s)
    expect(response).to have_http_status(:redirect)
  end

  def offer_for(choice)
    next_operation
    get confirm_package_organisation_ai_settings_path(org, ai_package_id: choice.id)
    page.find('input[name="offer_token"]', visible: :all).value
  end

  it 'binds consent to the displayed package, access and actor, then leaves approval at attempt zero' do
    selected = publish('another')
    token = offer_for(selected)
    confirm(publish('elsewhere'), offer_token: token)
    expect(live.resolve.order).to be_nil
    account_id = live.resolve.active.recipient.fetch('account_id')
    credential.update_column(:embedding_cost_per_1m_cents, 5)
    fresh = run_action(:inspect_access, credential_id: credential.id)
    run_action(:confirm, **fresh, account_id:, same_account: true)
    confirm(selected, offer_token: token)
    expect(live.resolve.order).to be_nil
    token = offer_for(selected)
    confirm(selected, offer_token: token)
    expect(live.resolve.order).to have_attributes(state: 'approved', attempt: 0)
    expect(org.reload.ai_package_id).to eq(package.id)
    expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
    expect(messages_for_job).to be_empty
    expect(wire.calls).to be_empty
  end

  it 'explains a refused transfer and withholds the confirmation control when the deployment is no longer uniform' do
    selected = publish('another')
    allow(described_class::Release).to receive(:call).and_return(false)
    get confirm_package_organisation_ai_settings_path(org, ai_package_id: selected.id)
    expect(page).to have_css('[data-model-reason="delivery"]')
    expect(page).to have_no_css('input[name="offer_token"]', visible: :all)
    expect(wire.calls).to be_empty
  end

  context 'before the first order', :first_approval do
    def open_choice(other)
      next_operation
      get confirm_package_organisation_ai_settings_path(org, ai_package_id: other.id)
      page
    end

    def standard_fields(other)
      open_choice(other).find("form[action='#{select_package_organisation_ai_settings_path(org)}']")
                        .all('input[type="hidden"]', visible: :all).to_h { |input| [input['name'].to_sym, input.value] }
    end

    it 'keeps a working index when a pre-release confirmation arrives after opening the installation' do
      space = Embeddings::EnsureSpace.call(organisation: org)
      org.update_column(:active_embedding_space_id, space.id)
      other = publish('another')
      allow(described_class::Release).to receive(:installed?).and_return(false)
      old = standard_fields(other)
      allow(described_class::Release).to receive(:installed?).and_return(true)
      clear_enqueued_jobs

      expect(open_choice(other)).to have_css('[data-model-check="cutover"]')
      expect(page).to have_no_css('input[name="selection_token"]', visible: :all)
      confirm(other, **old)
      fresh = Actors::SelectAiPackage.selection_params(org.reload, package: other)
      confirm(other, **fresh)
      expect(org.reload.ai_package_id).to eq(package.id)
      expect(org.active_embedding_space_id).to eq(space.id)
      expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
      expect(messages_for_job).to be_empty
      expect(wire.calls).to be_empty
    end

    it 'does not reopen the standard switch after an approval is cancelled before start' do
      space = Embeddings::EnsureSpace.call(organisation: org)
      org.update_column(:active_embedding_space_id, space.id)
      permit
      transition(:abort, approve_plan, reason: 'operator')
      other = publish('another')
      expect(open_choice(other)).to have_css('[data-model-check="cutover"]')
      confirm(other, **Actors::SelectAiPackage.selection_params(org.reload, package: other))
      expect(org.reload.ai_package_id).to eq(package.id)
      expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
      expect(wire.calls).to be_empty
    end

    [true, false].each do |with_pointer|
      it "protects a working access from another account on the same host and model (pointer: #{with_pointer})" do
        org.update_column(:active_embedding_space_id, Embeddings::EnsureSpace.call(organisation: org).id) if with_pointer
        access = create(:ai_credential, :openai_compatible, :eu_company, region: 'eu', access_token: wire.key('other'), api_base: credential.api_base)
        other = publish('first', access:, binding: SecureRandom.uuid)
        confirm(other, **Actors::SelectAiPackage.selection_params(org.reload, package: other))
        expect(org.reload.ai_package_id).to eq(package.id)
        expect(open_choice(other)).to have_css('[data-model-check="cutover"]')
        expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
        expect(wire.calls).to be_empty
      end
    end

    it 'cannot use package removal to reinterpret stock from an account without a stored space' do
      org.update_column(:embedding_access_token, nil)
      input = ticket_text('available after upgrade')
      key = Lalabase::Llm::Factory.embedding_space_for(org, space: :configured)
      old = create(:content_embedding, organisation: org, embeddable: input, **key)
      saved = old.attributes
      expect(org.active_embedding_space_id).to be_nil
      expect(EmbeddingSpace.count).to be_zero
      other = create(:ai_credential, :openai_compatible, :eu_company, region: 'eu', access_token: wire.key('other'), api_base: credential.api_base)
      destination = publish('first', access: other, binding: SecureRandom.uuid)
      confirm(nil, **Actors::SelectAiPackage.selection_params(org.reload, package: nil))
      expect(org.reload.ai_package_id).to be_nil
      expect(org.active_embedding_space.ai_credential_id).to eq(credential.id)
      confirm(destination, **Actors::SelectAiPackage.selection_params(org.reload, package: destination))
      expect(org.reload.ai_package_id).not_to eq(destination.id)
      confirm(package, **standard_fields(package))
      expect(org.reload.ai_package_id).to eq(package.id)
      expect(old.reload.attributes).to eq(saved)
      expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
      expect(wire.calls).to be_empty
    end

    %i[base token].each do |change|
      it "refuses a new #{change} on the same access after removing a package" do
        org.update_column(:embedding_access_token, nil)
        input = ticket_text('available after upgrade')
        key = Lalabase::Llm::Factory.embedding_space_for(org, space: :configured)
        create(:content_embedding, organisation: org, embeddable: input, **key)
        confirm(nil, **Actors::SelectAiPackage.selection_params(org.reload, package: nil))
        expect(org.reload.ai_package_id).to be_nil
        access = Admin::AiCredential.find(credential.id)
        access.update!(change == :base ? { api_base: 'https://other.example.com/v1' } : { access_token: wire.key('other') })
        confirm(package.reload, **Actors::SelectAiPackage.selection_params(org.reload, package:))
        expect(org.reload.ai_package_id).to be_nil
        expect(open_choice(package)).to have_css('[data-model-check="cutover"]')
        expect(wire.calls).to be_empty
      end
    end

    %i[before after].each do |when_declared|
      it "accepts a confirmed rotation declared #{when_declared} removal on the original deployment only" do
        org.update_column(:embedding_access_token, nil)
        proof = attest if when_declared == :before
        confirm(nil, **Actors::SelectAiPackage.selection_params(org.reload, package: nil))
        expect(org.reload.ai_package_id).to be_nil
        proof ||= attest
        credential.update_column(:access_token, wire.key('other'))
        expect(open_choice(package.reload)).to have_css('[data-model-check="cutover"]')
        facts = run_action(:inspect_access, credential_id: credential.id)
        run_action(:confirm, **facts, account_id: proof.fetch(:account_id), same_account: true)
        confirm(package, **standard_fields(package))
        expect(org.reload.ai_package_id).to eq(package.id)
        Embeddings::StandardIndex.embed('sample', org)
        expect(wire.calls.pluck(1, 4)).to eq([%w[vectors.example.com other]])
        credential.update_column(:api_base, 'https://other.example.com/v1')
        facts = run_action(:inspect_access, credential_id: credential.id)
        run_action(:confirm, **facts, account_id: proof.fetch(:account_id), same_account: true, tokens_per_input: 1000)
        expect { Embeddings::StandardIndex.embed('sample', org) }.to raise_error(Lalabase::Llm::Factory::MissingCredentialError)
        expect(wire.calls.size).to eq(1)
      end
    end

    it 'allows restoring the exact active access without starting another build' do
      space = Embeddings::EnsureSpace.call(organisation: org)
      org.update_columns(active_embedding_space_id: space.id, ai_package_id: nil, ai_package_tier_key: nil, embedding_access_token: nil)
      expect(open_choice(publish('another'))).to have_css('[data-model-check="cutover"]')
      confirm(package, **standard_fields(package))
      expect(org.reload.ai_package_id).to eq(package.id)
      expect(org.active_embedding_space_id).to eq(space.id)
      expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
      expect(wire.calls).to be_empty
    end

    it 'does not assume a missing pointer or disabled access means there are no old vectors' do
      input = ticket_text('from an earlier configuration')
      key = Lalabase::Llm::Factory.embedding_space_for(org, space: :configured)
      create(:content_embedding, organisation: org, embeddable: input, **key)
      org.update_columns(ai_package_id: nil, ai_package_tier_key: nil, embedding_access_token: nil)
      other = publish('another')
      expect(open_choice(other)).to have_css('[data-model-check="cutover"]')
      confirm(other, **Actors::SelectAiPackage.selection_params(org.reload, package: other))
      expect(org.reload.ai_package_id).to be_nil
      expect(wire.calls).to be_empty
    end

    it 'allows a first package for an unconfigured organisation without queuing a rebuild' do
      org.update_columns(ai_package_id: nil, ai_package_tier_key: nil, embedding_access_token: nil)
      other = publish('another')
      fields = standard_fields(other)
      expect(page).to have_css('[data-model-check="initial"]')
      confirm(other, **fields)
      expect(org.reload.ai_package_id).to eq(other.id)
      expect(org.active_embedding_space_id).to be_nil
      expect(queued(Embeddings::ReindexOrganisationJob)).to be_empty
      expect(messages_for_job).to be_empty
      expect(wire.calls).to be_empty
    end
  end

  context 'with the standard index still serving search' do
    include_context 'native access', 'openai'

    %i[approved building aborted].each do |phase|
      it "shows the effective model without generation counts during #{phase}", :first_approval do
        space = Embeddings::EnsureSpace.call(organisation: org)
        org.update_column(:active_embedding_space_id, space.id)
        permit
        order = approve_plan
        order = transition(:start, order) unless phase == :approved
        transition(:abort, order, reason: 'operator') if phase == :aborted
        next_operation
        get organisation_ai_sync_status_path(org)
        row = page.find('[data-model-role="active"]')
        expect(row).to have_css('[data-search-brief]', text: space.embedding_model)
        expect(row).to have_css('[data-search-detail]', text: space.embedding_model)
        expect(row).to have_no_css('p.tabular-nums')
        expect(page).to have_css('[data-model-role="approved"]', text: package.embedding_model) unless phase == :aborted
        expect(wire.calls).to be_empty
      end
    end
  end

  it 'keeps the existing search and indexing recipients visible until the initial start', :first_approval do
    space = Embeddings::EnsureSpace.call(organisation: org)
    org.update_column(:active_embedding_space_id, space.id)
    permit
    approve_plan
    get organisation_ai_settings_path(org)
    %i[search indexing].each do |task|
      label = I18n.t("views.organisations.ai_overview.activation.tasks.#{task}")
      expect(page).to have_css('li', text: /#{Regexp.escape(label)}.*vectors\.example\.com/m)
    end
    expect(wire.calls).to be_empty
  end

  it 'does not present a skipped count as empty when AI is off' do
    create(:project_capability, project:, description: 'example text')
    destination = publish('another')
    org.update_column(:ai_enabled, false)
    get confirm_package_organisation_ai_settings_path(org, ai_package_id: destination.id)
    expect(page).to have_no_css('#model_check_scope')
    expect(page).to have_no_css('input[name="offer_token"]', visible: :all)
    expect(wire.calls).to be_empty
  end

  it 'discloses the actual search access before reactivation, even with no selected package' do
    org.update_columns(ai_package_id: nil, ai_package_tier_key: nil, ai_enabled: false)
    get organisation_ai_settings_path(org)
    expect(page).to have_text('vectors.example.com')
    expect(wire.calls).to be_empty
  end

  it 'shows separate active and approved models in indexing, the overview and the operator area' do
    selected = publish('another')
    confirm(selected, offer_token: offer_for(selected))
    [organisation_ai_overview_path(org), organisation_ai_sync_status_path(org)].each do |location|
      next_operation
      get location
      expect(page).to have_css('[data-generation-state="approved"]', text: 'first')
      expect(page).to have_css('[data-generation-state="approved"]', text: 'another')
    end
    next_operation
    post admin_log_in_path, params: { email: operator.email, password: operator.password }
    expect(response).to redirect_to(admin_dashboard_path)
    get admin_organisation_path(org)
    expect(page).to have_css('[data-generation-state="approved"]', text: 'another')
    expect(wire.calls).to be_empty
  end

  it 'distinguishes an empty index from one that could not be counted in the summary' do
    scope = 'views.organisations.ai_overview.model_change'
    get organisation_ai_sync_status_path(org)
    expect(page).to have_css('[data-model-role="active"] [data-search-brief]', text: I18n.t("#{scope}.summary.empty"))

    ProjectLayer4Vision.insert_all!([{ organisation_id: org.id, project_id: project.id, content: '', created_at: Time.current, updated_at: Time.current }])
    next_operation
    get organisation_ai_sync_status_path(org)
    expect(page).to have_text(I18n.t("#{scope}.unverified"))
    expect(page).to have_no_text(I18n.t("#{scope}.summary.empty"))
    expect(page).to have_no_text(I18n.t("#{scope}.summary.ready"))
    expect(wire.calls).to be_empty
  end

  it 'counts the same texts separately for the current search and the build in progress' do
    create(:project_capability, project:, description: 'example text')
    note_text('another text', create_embeddings: true)
    transition(:start, customer_order)
    next_operation
    get organisation_ai_sync_status_path(org)
    { active: :partial, approved: :progress }.each do |role, key|
      summary = I18n.t("views.organisations.ai_overview.model_change.summary.#{key}", matched: 0, expected: 2)
      expect(page).to have_css("[data-model-role='#{role}'] [data-search-brief]", text: summary)
    end
    expect(wire.calls).to be_empty
  end

  %i[approved cancelled revoked building].each do |phase|
    it "keeps manual standard catch-up on the indexing page only while allowed during #{phase}", :first_approval do
      space = Embeddings::EnsureSpace.call(organisation: org)
      org.update_column(:active_embedding_space_id, space.id)
      permit
      order = approve_plan
      order = transition(:start, order) unless phase == :approved
      if phase == :revoked
        proof = described_class::Attestation.new(organisation_id: org.id, credential_id: credential.id).current
        run_action(:revoke, credential_id: credential.id, previous_id: proof.fetch('id'), account_id: proof.fetch('account_id'))
      end
      transition(:abort, order, reason: 'operator') if %i[cancelled revoked].include?(phase)
      create(:note, organisation: org, project:, creator: admin, create_embeddings: true, content: 'waiting')
      clear_enqueued_jobs
      next_operation
      path = reprocess_embeddings_organisation_ai_sync_status_path(org)
      get organisation_ai_sync_status_path(org)
      allowed = %i[approved cancelled].include?(phase)
      expect(page.has_css?("form[action='#{path}']")).to eq(allowed)
      expect(page).to have_no_css('input[name="index_receipt"]', visible: :all)
      expect(queued(EmbeddingProcessingJob)).to be_empty
      next_operation
      post path
      expect(queued(EmbeddingProcessingJob).size).to eq(allowed ? 1 : 0)
      expect(messages_for_job).to be_empty
      expect(wire.calls).to be_empty
    end
  end

  it 'addresses manual catch-up to the active generation before a confirmed switch starts' do
    note_text('word', create_embeddings: true).fragmentable.update_column(:embeddings_creation_flag, false)
    order = customer_order
    clear_enqueued_jobs
    next_operation
    get organisation_ai_sync_status_path(org)
    field = page.find('input[name="index_receipt"]', visible: :all)
    path = reprocess_embeddings_organisation_ai_sync_status_path(org)
    next_operation
    post path, params: { index_receipt: field.value }
    expect(messages_for_job.sole).to include('work' => 'content', 'activation_id' => order.from_activation_id)
    transition(:start, order)
    clear_enqueued_jobs
    next_operation
    post path, params: { index_receipt: field.value }
    expect(messages_for_job).to be_empty
    expect(queued(EmbeddingProcessingJob)).to be_empty
    expect(wire.calls).to be_empty
  end

  it 'requires a current activation for manual catch-up, with no transfer in the request' do
    note = note_text('word', create_embeddings: true).fragmentable
    note.update_column(:embeddings_creation_flag, false)
    clear_enqueued_jobs
    get organisation_ai_sync_status_path(org)
    field = page.find('input[name="index_receipt"]', visible: :all)
    path = reprocess_embeddings_organisation_ai_sync_status_path(org)
    post path, params: { index_receipt: 'stale' }
    expect(queued(EmbeddingProcessingJob)).to be_empty
    expect(messages_for_job).to be_empty
    next_operation
    post path, params: { index_receipt: field.value }
    expect(messages_for_job.sole).to include('work' => 'content', 'activation_id' => live.resolve.activation_id)
    expect(wire.calls).to be_empty
    clear_enqueued_jobs
    transition(:start, customer_order)
    clear_enqueued_jobs
    post path, params: { index_receipt: field.value }
    expect(messages_for_job).to be_empty
    expect(queued(EmbeddingProcessingJob)).to be_empty
  end

  it 'reactivates AI without rebuilding or reviving an order' do
    post deactivate_organisation_ai_settings_path(org)
    expect(org.reload.ai_enabled?).to be(false)
    next_operation
    post activate_organisation_ai_settings_path(org)
    expect(org.reload.ai_enabled?).to be(true)
    expect(queued(EmbeddingProcessingJob)).to be_empty
    expect(messages_for_job).to be_empty
    expect(wire.calls).to be_empty
  end
end
