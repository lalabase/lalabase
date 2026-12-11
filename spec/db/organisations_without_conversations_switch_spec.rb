# frozen_string_literal: true

require 'rails_helper'

# What: the schema after the switch of the conversations left (step 2 of 2).
# Why:  Conversations are on in every organisation. Step 1 removed every reader
#       of organisations.conversations_enabled and parked the column in
#       ignored_columns; here the column is gone, and nothing parks it any more:
#       a leftover ignored_columns entry would hide a column that a later
#       feature of the same name adds.
RSpec.describe 'Schema without the conversations switch' do
  let(:connection) { ActiveRecord::Base.connection }

  it 'has no conversations_enabled column on organisations' do
    expect(connection.column_exists?(:organisations, :conversations_enabled)).to be(false)
  end

  it 'parks no column of the switch any more' do
    expect(Organisation.ignored_columns).not_to include('conversations_enabled')
    expect(Admin::Organisation.ignored_columns).not_to include('conversations_enabled')
  end
end
