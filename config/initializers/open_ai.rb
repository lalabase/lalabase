# frozen_string_literal: true

OpenAI.configure do |config|
  config.access_token = ENV.fetch('OPENAI_ACCESS_TOKEN', nil)
  config.organization_id = ENV.fetch('OPENAI_ORGANIZATION_ID', nil)
  # Off on purpose. Switched on, the client writes every error answer to standard
  # output, whole. Lalabase::Llm::OpenAiProvider#with_mapped_errors decides what of an
  # answer is said and logged: the status and the provider's sentence, and the status
  # alone for a key that was not taken (the sentence of a 401 quotes characters of the
  # key) and for an endpoint a customer typed. The client's own line held all of it.
  # Guard: spec/services/lalabase/llm/open_ai_provider_http_errors_spec.rb.
  config.log_errors = false
end
