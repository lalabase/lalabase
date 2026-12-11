# frozen_string_literal: true

require 'rails_helper'

# What:  what the server answers the open overview when it asks for its widgets again
#        (overview_refresh_controller): the page's own address, as a frame load and as a script
#        (Turbo-Frame: overview, X-Requested-With), following no redirect.
# Type:  Request spec.
# Why:   The controller reads only a few kinds of answer, and each must be the one it expects:
#        the overview's body inside its frame (drawn, the rest of the answer left alone), a 401
#        for an ended session (it draws nothing and asks at the next return; a redirect to the
#        sign-in would make the page leave), and a redirect where the server shows something else (the page leaves). The
#        answer is the page as a reload draws it, so the visit of "Seit dem letzten Besuch" is
#        noted as for a reload. Which answers the browser draws: the JS specs of the controller;
#        that it draws them on the real page: spec/system/overview_refresh_spec.rb.
RSpec.describe 'The open overview asks again', type: :request do
  let(:organisation) { create(:organisation) }
  let(:role) { create(:role, organisation: organisation, title: 'account_admin') }
  let(:user) { create(:user) }
  let!(:membership) do
    ActsAsTenant.with_tenant(organisation) do
      create(:membership, user: user, organisation: organisation, role: role, active: true)
    end
  end

  let(:as_the_page) { { 'Turbo-Frame' => 'overview', 'X-Requested-With' => 'XMLHttpRequest', 'Accept' => 'text/html' } }

  before { ActsAsTenant.current_tenant = organisation }
  after { ActsAsTenant.current_tenant = nil }

  def ask = get(organisation_root_path(organisation), headers: as_the_page)
  def visit_stamps = user.reload.preference_store.overview_visit(organisation)

  it 'answers the body of the overview inside its frame, without the application around it' do
    sign_in user

    ask

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('text/html')
    html = Nokogiri::HTML(response.body)
    body = html.at_css('turbo-frame#overview [data-overview-refresh-target~="body"]')
    expect(body).to be_present
    expect(body.text).to include(I18n.t('overview.widgets.since_last_visit'))
    expect(html.at_css('turbo-frame#overview[data-controller~="overview-refresh"]')).to be_present
    expect(html.at_css('#assistant_panel')).to be_nil
  end

  # The person came back to the page: as a reload, it is their visit.
  it 'notes the visit as a reload does' do
    sign_in user

    expect { ask }.to change { visit_stamps['last_view'] }.from(nil)
  end

  it 'answers an ended session with 401, not with the way to the sign-in' do
    ask

    expect(response).to have_http_status(:unauthorized)
  end

  it 'answers a member who was deactivated with a redirect, and no widget' do
    ActsAsTenant.with_tenant(organisation) { membership.update!(active: false) }
    sign_in user

    ask

    expect(response).to have_http_status(:redirect)
    expect(response.body).not_to include('data-overview-refresh-target')
  end

  it 'answers a guest of a conversation with the redirect to where a guest starts' do
    ActsAsTenant.with_tenant(organisation) { membership.update!(role: Role.guest_for(organisation)) }
    sign_in user

    ask

    expect(response).to have_http_status(:redirect)
    expect(response.body).not_to include('data-overview-refresh-target')
  end
end
