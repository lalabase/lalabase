# frozen_string_literal: true

require 'rails_helper'

# What:  somebody who accepts an invitation and forgets the terms box is told so, with real
#        clicks: the browser stops at the box, and when the form is sent all the same, the
#        answer of the server shows its message and keeps the names.
# Why:   the server answered 200, which Turbo drops when a form was sent: nothing happened
#        on the page, and the request spec had the 200 pinned.
RSpec.describe 'Accepting an invitation without the terms', type: :system do
  let(:organisation) { create(:organisation) }
  let(:invitation) do
    ActsAsTenant.with_tenant(organisation) do
      create(:invitation, organisation: organisation, email: 'neu@example.com', inviter: create(:user), sent_at: 1.hour.ago)
    end
  end
  let(:message) { I18n.t('flash.accept_invitations.accept_terms', locale: :de) }

  before do
    Prosopite.pause
    visit organisation_accept_invitation_path(organisation_id: organisation.id, token: invitation.token, locale: :de)
    fill_in 'invitation_first_name', with: 'Otto'
    fill_in 'invitation_last_name', with: 'Neuling'
    fill_in 'invitation_password', with: 'securePassword1!'
    fill_in 'invitation_password_confirmation', with: 'securePassword1!'
  end

  after { Prosopite.resume }

  def accept
    click_on I18n.t('views.organisations.accept_invitations.show.submit', locale: :de)
  end

  it 'stops at the box before anything is sent' do
    accept

    expect(page.evaluate_script('document.activeElement.id')).to eq('invitation_terms_accepted')
    expect(page).to have_no_text(message)
  end

  it 'shows the message of the server when the form is sent all the same' do
    page.execute_script("document.getElementById('invitation_terms_accepted').form.noValidate = true")
    accept

    expect(page).to have_text(message)
    expect(page).to have_field('invitation_first_name', with: 'Otto')
    expect(page).to have_field('invitation_last_name', with: 'Neuling')
    expect(invitation.reload.accepted_at).to be_nil
  end
end
