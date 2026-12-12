# frozen_string_literal: true

# What: Request spec for the ask-AI CODE → FLASH mapping in posts#create after the
#   orchestration moved into Actors::CreateAiPost.
# Why: the six former rescue branches must still produce the SAME flash copy. The
#   actor unit spec pins code assignment; this pins the controller's
#   ai_post_error_flash mapping end-to-end (and the happy path writing an AI post).
# Contract: user post is ALWAYS saved; AI failure only sets an alert; the flash text
#   equals the pre-refactor copy for every failure class.

require 'rails_helper'

RSpec.describe 'Organisations::Posts ask_ai code→flash mapping', type: :request do
  let(:organisation) { create(:organisation) } # ai_enabled defaults to true in factories
  let(:user) { create(:user) }
  let(:role) { ActsAsTenant.with_tenant(organisation) { create(:admin_role, organisation: organisation) } }
  let!(:membership) do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: role, active: true)
    end
  end
  let(:project) { ActsAsTenant.with_tenant(organisation) { create(:project, organisation: organisation) } }
  let(:ticket) do
    ActsAsTenant.with_tenant(organisation) do
      create(:ticket, project: project, organisation: organisation, creator: user)
    end
  end

  let(:provider) { instance_double(Lalabase::Llm::OpenAiProvider) }
  let(:chat_result) { { content: '<strong>AI</strong>', token_usage: { total_tokens: 10 }, model_used: 'gpt-4o-mini' } }

  before do
    sign_in user
    ActsAsTenant.current_tenant = organisation
    Current.user = user
    allow(Lalabase::Llm::UsageTracking).to receive(:record)
  end

  after { Current.reset }

  def ask_ai
    post organisation_project_ticket_posts_path(organisation, project, ticket),
         params: { post: { content: 'Please summarise' }, ask_ai: '1' }
  end

  def post_count
    ActsAsTenant.with_tenant(organisation) { ticket.posts.count }
  end

  context 'happy path (AI enabled + AI user present)' do
    let!(:ai_user) { create(:user, is_ai: true) }

    before do
      allow(Lalabase::Llm::Factory).to receive(:build).and_return(provider)
      allow(provider).to receive(:chat).and_return(chat_result)
    end

    it 'saves the user post AND an AI reply, with no alert' do
      expect { ask_ai }.to change { post_count }.by(2)
      expect(flash[:alert]).to be_blank
    end
  end

  context 'provider failures map to the existing flash copy' do
    let!(:ai_user) { create(:user, is_ai: true) }

    it 'AiDisabledError → disabled_member_hint (only the user post is saved)' do
      allow(Lalabase::Llm::Factory).to receive(:build).and_raise(Lalabase::Llm::AiDisabledError.new('off'))
      expect { ask_ai }.to change { post_count }.by(1)
      expect(flash[:alert]).to eq(I18n.t('shared.ai.disabled_member_hint'))
    end

    it 'QuotaExceededError → quota_exhausted_member_hint' do
      allow(Lalabase::Llm::Factory).to receive(:build).and_raise(Lalabase::Llm::QuotaExceededError.new('q'))
      ask_ai
      expect(flash[:alert]).to eq(I18n.t('shared.ai.quota_exhausted_member_hint'))
    end

    it 'MissingCredentialError → ai_not_configured' do
      allow(Lalabase::Llm::Factory).to receive(:build)
        .and_raise(Lalabase::Llm::Factory::MissingCredentialError.new('no cred'))
      ask_ai
      expect(flash[:alert]).to eq(I18n.t('flash.posts.ai_not_configured'))
    end

    it 'chat AuthError → ai_invalid_key' do
      allow(Lalabase::Llm::Factory).to receive(:build).and_return(provider)
      allow(provider).to receive(:chat).and_raise(Lalabase::Llm::Provider::AuthError.new('401'))
      ask_ai
      expect(flash[:alert]).to eq(I18n.t('flash.posts.ai_invalid_key'))
    end

    # The one provider error whose message is printed on the page, and only where
    # the organisation runs on its own access: the provider's sentence is about
    # their account then. Every provider raises this class for a request it refused
    # (Provider::HTTP_STATUS_ERRORS).
    context 'when the provider refuses the request' do
      before do
        allow(Lalabase::Llm::Factory).to receive(:build).and_return(provider)
        allow(provider).to receive(:chat).and_raise(
          Lalabase::Llm::Provider::RequestRefusedError.new('openai HTTP 404: no such model in org-of-the-access')
        )
      end

      it 'prints the provider\'s sentence on the own access of the organisation' do
        organisation.update!(ai_provider: AiCredential::PROVIDER_OPENAI, ai_access_token: "sk-#{'a' * 48}")

        ask_ai

        expect(flash[:alert])
          .to eq(I18n.t('flash.posts.ai_error', error: 'openai HTTP 404: no such model in org-of-the-access'))
      end

      # The flash lives in the session cookie, which holds 4 KB: a page of a gateway,
      # handed on whole, ended the request with a 500 after the comment was written.
      it 'answers also where a page refused the request on the organisation\'s Anthropic access' do
        organisation.update!(ai_provider: AiCredential::PROVIDER_ANTHROPIC, ai_access_token: "sk-ant-#{'a' * 48}")
        sdk_messages = instance_double(Anthropic::Resources::Messages)
        allow(Anthropic::Client).to receive(:new).and_return(instance_double(Anthropic::Client, messages: sdk_messages))
        allow(sdk_messages).to receive(:create).and_raise(
          Anthropic::Errors::APIStatusError.for(
            url: URI('https://api.anthropic.com/v1/messages'), status: 403, headers: {},
            body: "<html><title>403 Forbidden</title>#{SecureRandom.hex(4000)}</html>", request: nil, response: nil
          )
        )
        allow(Lalabase::Llm::Factory).to receive(:build)
          .and_return(Lalabase::Llm::AnthropicProvider.new(api_key: 'sk-ant-test'))

        expect { ask_ai }.to change { post_count }.by(1)

        expect(response).to have_http_status(:redirect)
        expect(flash[:alert]).to include('403 <html><title>403 Forbidden</title>')
      end

      # A sentence about an access of the operator names the operator's account
      # (a project, a region, a limit) to a member of any organisation on it.
      it 'says that the AI could not be used and nothing of the provider\'s sentence on an access of the operator' do
        expect { ask_ai }.to change { post_count }.by(1)

        expect(flash[:alert]).to eq(I18n.t('flash.posts.ai_fallback'))
        follow_redirect!
        expect(response.body).to include(CGI.escapeHTML(I18n.t('flash.posts.ai_fallback')))
        expect(response.body).not_to include('org-of-the-access')
        expect(response.body).not_to include('HTTP 404')
      end
    end
  end

  context 'missing AI user → generic fallback' do
    before do
      # No is_ai user in the DB.
      allow(Lalabase::Llm::Factory).to receive(:build).and_return(provider)
      allow(provider).to receive(:chat).and_return(chat_result)
    end

    it 'ai_fallback (user post still saved, no AI post)' do
      expect { ask_ai }.to change { post_count }.by(1)
      expect(flash[:alert]).to eq(I18n.t('flash.posts.ai_fallback'))
    end
  end
end
