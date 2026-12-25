# frozen_string_literal: true

# See EmbeddingSourcePart. to_prepare: both classes and the concern are reloaded.
Rails.application.config.to_prepare do
  [ActionText::RichText, ActiveStorage::Attachment].each { |part| part.include(EmbeddingSourcePart) }
  ActiveStorage::Blob.include(EmbeddingSourceBlob)
end

# Prime once for the lifetime of the process. Schema creation and asset
# compilation need no database. A later real use still has to check.
Rails.application.config.after_initialize do
  next if defined?(Rake) && Rake.application.top_level_tasks.any?

  Embeddings::Installation.installed? if SystemSetting.table_exists?
rescue ActiveRecord::NoDatabaseError, ActiveRecord::ConnectionNotEstablished
  nil
end
