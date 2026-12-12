# frozen_string_literal: true

# Conversations are on in every organisation. The release before removed every
# reader of the switch and parked the column in ignored_columns of both models;
# this drops the column. Reversible: down brings it back as it was, false for
# every organisation, which nothing reads.
class RemoveConversationsEnabledFromOrganisations < ActiveRecord::Migration[8.1]
  def change
    remove_column :organisations, :conversations_enabled, :boolean, default: false, null: false
  end
end
