# frozen_string_literal: true

# What an answer with an HTTP error status means for a caller of an LLM provider,
# written out once for the specs that hold the providers to it (the table itself in
# provider_spec.rb, the OpenAI family through its real client, Vertex through its
# raw answers). Deliberately NOT read from Lalabase::Llm::Provider::HTTP_STATUS_ERRORS:
# a spec that asked the code for the expectation would agree with every mistake in it.
#
# Each copy a caller shows hangs on one of these classes: AuthError is "the key was
# rejected", RateLimitError and Error are "try again later", RequestRefusedError is
# "waiting changes nothing, look at the access". A status that moves here moves a
# sentence somebody reads.
module LlmHttpStatuses
  # Asked for, not a constant: a support file is loaded before an example needs the
  # application's classes.
  def self.table
    provider = Lalabase::Llm::Provider
    {
      400 => provider::RequestRefusedError, # a parameter or a prompt the model does not take
      401 => provider::AuthError,           # the key is not accepted
      402 => provider::RequestRefusedError, # the balance is used up
      403 => provider::RequestRefusedError, # the key may not do this
      404 => provider::RequestRefusedError, # a model the key does not reach
      405 => provider::RequestRefusedError,
      408 => provider::Error,               # the provider gave up waiting: again
      409 => provider::Error,               # a conflict with another request: again
      410 => provider::RequestRefusedError, # a model that was retired
      413 => provider::RequestRefusedError, # the request is too large
      415 => provider::RequestRefusedError,
      422 => provider::RequestRefusedError, # understood and not taken
      429 => provider::RateLimitError,      # too many requests: later
      500 => provider::Error,
      502 => provider::Error,
      503 => provider::Error,
      504 => provider::Error,
      529 => provider::Error                # overloaded
    }
  end

  # What the error of a status says: who answered, the status, and the provider's own
  # sentence. Not for a 401: what a provider writes about a key can quote the key
  # (OpenAI names its first and last characters), and the message is logged.
  def self.message(label, status, words)
    status == 401 ? "#{label} HTTP 401" : "#{label} HTTP #{status}: #{words}"
  end

  # The real OpenAI client with only its socket replaced: OpenAI::Client, the Faraday
  # connection it builds for every request and the middleware that raises are the
  # gem's own, so an example sees the error a server's answer really becomes (its
  # class, its status, its parsed body). A double that raised
  # `Faraday::UnauthorizedError.new('401')` carried no answer at all.
  module OpenAiSocket
    JSON_ANSWER = { 'Content-Type' => 'application/json' }.freeze

    def open_ai_socket
      @open_ai_socket ||= Faraday::Adapter::Test::Stubs.new
    end

    # Call in a `before`: every client a provider builds from then on talks to
    # `open_ai_socket`. The block a provider hands to the client (the address check of
    # OpenAiCompatibleProvider) is replaced: nothing here opens a connection.
    def answer_open_ai_clients_from_the_socket
      socket = open_ai_socket
      allow(OpenAI::Client).to receive(:new).and_wrap_original do |original, *args, **options|
        original.call(*args, **options) { |connection| connection.adapter(:test, socket) }
      end
    end

    # open_ai_answers(:post, '/v1/chat/completions', status: 404, body: { error: { message: '...' } })
    # A body that is no String is sent as JSON. A request that streams gets the body
    # as its one chunk, the status standing before it, as a socket adapter does it.
    def open_ai_answers(verb, path, status:, body: nil, headers: JSON_ANSWER)
      text = body.is_a?(String) ? body : JSON.generate(body)
      open_ai_socket.public_send(verb, path) do |env|
        on_data = env.request.on_data
        next [status, headers, text] unless on_data

        env.status = status
        on_data.call(text, text.bytesize, env)
        [status, headers, '']
      end
    end

    # A request that gets no answer: the block raises what the socket would.
    def open_ai_fails(verb, path, error)
      open_ai_socket.public_send(verb, path) { raise error }
    end
  end
end
