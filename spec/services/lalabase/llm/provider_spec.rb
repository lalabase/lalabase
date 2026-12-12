# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Lalabase::Llm::Provider do
  subject(:provider) { described_class.new(api_key: 'k') }

  describe Lalabase::Llm::Provider::TruncatedError do
    it 'is a Provider::Error, so every caller that rescues Error behaves as before' do
      expect(described_class.ancestors).to include(Lalabase::Llm::Provider::Error)
    end

    it 'always carries a Hash as result, also when raised without one or with nil' do
      expect(described_class.new('cut').result).to eq({})
      expect(described_class.new('cut', result: nil).result).to eq({})
    end
  end

  describe '#chat / #stream_chat / #embed' do
    it 'raises NotImplementedError on chat' do
      expect { provider.chat(messages: []) }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError on stream_chat' do
      expect { provider.stream_chat(messages: []) { |_| } }.to raise_error(NotImplementedError)
    end

    it 'raises NotSupportedError on embed by default' do
      expect { provider.embed(text: 'x') }.to raise_error(described_class::NotSupportedError)
    end

    it 'raises NotImplementedError on default_chat_model' do
      expect { provider.default_chat_model }.to raise_error(NotImplementedError)
    end

    it 'raises NotImplementedError on connectivity_check (concrete providers must implement it)' do
      expect { provider.connectivity_check }.to raise_error(NotImplementedError)
    end
  end

  # The second half of "Verbindung testen" (2026-12-10): one tiny chat with the model a
  # real request uses, because listing models could not see a chat the provider refuses.
  describe '#answer_check' do
    it 'sends the fixed sentence with the small budget and reports success' do
      allow(provider).to receive(:chat).and_return(content: 'OK')

      expect(provider.answer_check).to be(true)
      expect(provider).to have_received(:chat)
        .with(messages: described_class::ANSWER_CHECK_MESSAGES, max_tokens: described_class::ANSWER_CHECK_MAX_TOKENS)
    end

    # A thinking model can spend the whole budget before its first word; the provider
    # accepted the request all the same, which is the question.
    it 'counts an answer cut at the limit as accepted' do
      allow(provider).to receive(:chat).and_raise(described_class::TruncatedError, 'cut')

      expect(provider.answer_check).to be(true)
    end

    it 'raises what the chat raises otherwise, so the check can name it' do
      allow(provider).to receive(:chat).and_raise(described_class::RequestRefusedError, '400 temperature')

      expect { provider.answer_check }.to raise_error(described_class::RequestRefusedError, /temperature/)
    end
  end

  # Whether the connection test may show the words of a failure: never for an address
  # the customer typed (AiConnectionCheckable).
  describe '#customer_endpoint?' do
    it 'is false for the fixed endpoint of the provider' do
      expect(described_class.new(api_key: 'k').customer_endpoint?).to be(false)
    end

    it 'is false for the endpoint an operator put on a credential' do
      expect(described_class.new(api_key: 'k', uri_base: 'https://llm.example.com/v1', operator_endpoint: true)
        .customer_endpoint?).to be(false)
    end

    it 'is true for an endpoint the organisation typed' do
      expect(described_class.new(api_key: 'k', uri_base: 'https://llm.example.com/v1').customer_endpoint?).to be(true)
    end
  end

  # The per-text fallback (KI-Pakete P4a+). NOT a placeholder: the Vertex :predict
  # endpoint accepts one instance per call, so GoogleVertexProvider stays on this
  # path deliberately — and it is the path that has to keep the token sum honest,
  # because the bill hangs on the token count, not on how many HTTP calls carried it.
  describe '#embed_batch_with_usage (base fallback)' do
    # A minimal concrete provider: only #embed_with_usage, exactly what a
    # single-instance endpoint implements.
    let(:single_call_provider) do
      Class.new(described_class) do
        def embed_with_usage(text:, model: nil) # rubocop:disable Lint/UnusedMethodArgument
          { embedding: [text.length.to_f], total_tokens: text.length }
        end
      end.new(api_key: 'k')
    end

    it 'sums the tokens of every single-text call and keeps the vectors in order' do
      result = single_call_provider.embed_batch_with_usage(texts: %w[ab abcd])

      expect(result[:embeddings]).to eq([[2.0], [4.0]])
      # 2 + 4 — the assertion that separates summing from taking the last (which
      # would be 4) or the first (2). Both would look plausible on a single input.
      expect(result[:total_tokens]).to eq(6)
    end

    it 'lets #embed_batch delegate here, so the metered path is the only path' do
      expect(single_call_provider.embed_batch(texts: %w[ab abcd])).to eq([[2.0], [4.0]])
    end

    it 'raises NotSupportedError by default, like #embed' do
      expect { provider.embed_batch_with_usage(texts: ['x']) }
        .to raise_error(described_class::NotSupportedError)
    end
  end

  describe '.provider_name' do
    it 'returns the underscored class name without "Provider" suffix' do
      stub_const('Lalabase::Llm::FooBarProvider', Class.new(described_class))
      expect(Lalabase::Llm::FooBarProvider.provider_name).to eq('foo_bar')
    end
  end

  describe '.supports_embeddings?' do
    # Capability declaration (S1): drives the purpose validation in
    # AiCredentialProviderRules. The base class must default to FALSE so a new
    # provider cannot silently claim an embedding capability it does not have.
    it 'defaults to false on the base class' do
      expect(described_class.supports_embeddings?).to be(false)
    end

    it 'is inherited as false by a plain subclass' do
      stub_const('Lalabase::Llm::ChatOnlyProvider', Class.new(described_class))
      expect(Lalabase::Llm::ChatOnlyProvider.supports_embeddings?).to be(false)
    end
  end

  describe 'DEFAULT_EMBEDDING_DIMS (v2 §3.2 — renamed from EXPECTED_EMBEDDING_DIMS)' do
    # The constant was renamed from EXPECTED_EMBEDDING_DIMS to signal that 1536 is
    # now only the DEFAULT, not a hard lane. Pin both the value and the removal of
    # the old name so a stray reference to the old constant fails loudly.
    it 'is 1536' do
      expect(described_class::DEFAULT_EMBEDDING_DIMS).to eq(1536)
    end

    it 'no longer defines the old EXPECTED_EMBEDDING_DIMS name' do
      expect(described_class.const_defined?(:EXPECTED_EMBEDDING_DIMS)).to be(false)
    end
  end

  describe '#guard_dimensions (configurable dimension guard, v2 §3.2)' do
    # guard_dimensions is protected; call via send. The expected dimension is the
    # CONFIGURED embedding_dims when set, else DEFAULT_EMBEDDING_DIMS — so nil
    # behaves exactly like the old hard 1536 lane, and a configured non-1536 space
    # accepts its own size and rejects others (the space is the (provider, model,
    # dims) triple, not just any 1536 vector).
    def guarded(vector, **kwargs)
      described_class.new(api_key: 'k', **kwargs).send(:guard_dimensions, vector)
    end

    context 'with no configured dim (nil → DEFAULT 1536, unchanged v1 behaviour)' do
      it 'accepts exactly 1536' do
        expect { guarded(Array.new(1536, 0.0)) }.not_to raise_error
      end

      [1535, 1537].each do |dims|
        it "rejects #{dims} (n-1/n+1 boundary against the default)" do
          expect { guarded(Array.new(dims, 0.0)) }
            .to raise_error(described_class::DimensionMismatchError, /#{dims} dimensions, expected 1536/)
        end
      end

      it 'drops the misleading "1536-dim models only" wording (v2 rewording)' do
        expect { guarded(Array.new(1000, 0.0)) }
          .to raise_error(described_class::DimensionMismatchError) do |e|
          expect(e.message).not_to include('1536-dim models only')
        end
      end
    end

    context 'with a configured dim (the space is the triple)' do
      it 'accepts a vector matching the configured 1024' do
        expect { guarded(Array.new(1024, 0.0), embedding_dims: 1024) }.not_to raise_error
      end

      it 'rejects the default 1536 when 1024 is configured' do
        expect { guarded(Array.new(1536, 0.0), embedding_dims: 1024) }
          .to raise_error(described_class::DimensionMismatchError, /1536 dimensions, expected 1024/)
      end

      it 'enforces the 767/768/769 boundary for a 768-configured space' do
        expect { guarded(Array.new(768, 0.0), embedding_dims: 768) }.not_to raise_error
        expect { guarded(Array.new(767, 0.0), embedding_dims: 768) }
          .to raise_error(described_class::DimensionMismatchError)
        expect { guarded(Array.new(769, 0.0), embedding_dims: 768) }
          .to raise_error(described_class::DimensionMismatchError)
      end
    end
  end

  describe 'error hierarchy' do
    # Iterate over the full set so removing any one class from the file fails fast.
    {
      AuthError: described_class::AuthError,
      RateLimitError: described_class::RateLimitError,
      NotSupportedError: described_class::NotSupportedError
    }.each_pair do |name, klass|
      it "#{name} descends from Provider::Error (so a single rescue catches it)" do
        expect(klass.ancestors).to include(described_class::Error)
      end
    end

    it 'Error descends from StandardError (so generic rescue catches the family)' do
      expect(described_class::Error.ancestors).to include(StandardError)
    end

    it 'AuthError and RateLimitError are not aliases of each other (rescue precedence matters)' do
      expect(described_class::AuthError).not_to equal(described_class::RateLimitError)
    end
  end

  # The one table every provider that reads an HTTP status itself goes by (the
  # OpenAI family, Vertex). One example per status, against the classes written out
  # in spec/support/llm_http_statuses.rb: each copy a caller shows hangs on one of
  # them (key rejected, later, refused), so a status that moves turns a line red.
  describe 'the error of an HTTP status (#http_status_error)', :ci_guard do
    # A provider with a name: the base class itself has none.
    let(:named_provider) { stub_const('Lalabase::Llm::BaseProvider', Class.new(described_class)) }

    def error_for(status, body = nil, **options)
      named_provider.new(api_key: 'k', **options).send(:http_status_error, status, body)
    end

    LlmHttpStatuses.table.each do |status, error_class|
      it "reads HTTP #{status} as #{error_class.name.demodulize}" do
        error = error_for(status, { 'error' => { 'message' => 'the words' } })

        expect(error.class).to eq(error_class)
        expect(error.message).to eq(LlmHttpStatuses.message('base', status, 'the words'))
      end
    end

    it 'reads a 4xx nobody listed as refused, up to the last one: the request arrived and was not taken' do
      expect([error_for(418), error_for(451), error_for(499)].map(&:class).uniq)
        .to eq([described_class::RequestRefusedError])
    end

    it 'reads everything that is no 4xx as the provider failing, also a status outside the error range' do
      expect([error_for(302), error_for(399), error_for(599), error_for(0), error_for(nil)].map(&:class).uniq)
        .to eq([described_class::Error])
    end

    it 'takes the status as a number or as text' do
      expect(error_for('401').class).to eq(described_class::AuthError)
    end

    it 'names the provider, by the name it is shown under' do
      expect(error_for(404, nil, provider_name: 'Mistral EU').message).to start_with('Mistral EU HTTP 404')
    end

    # A caller that must not log the provider's words (the request it answers
    # carries somebody's text) logs the class and this.
    it 'keeps the status at the error' do
      statuses = LlmHttpStatuses.table.keys

      expect(statuses.map { |status| error_for(status).http_status }).to eq(statuses)
      expect(error_for('404').http_status).to eq(404)
      expect(described_class::Error.new('made by hand').http_status).to be_nil
      expect(described_class::TruncatedError.new('cut short', result: {}).http_status).to be_nil
    end

    describe '.error_kind' do
      it 'names the class and the status of an error made from an answer, and none of its words' do
        error = error_for(404, { 'error' => { 'message' => 'the words' } })

        expect(described_class.error_kind(error)).to eq('Lalabase::Llm::Provider::RequestRefusedError (HTTP 404)')
      end

      it 'names the class alone of every other error' do
        expect(described_class.error_kind(described_class::Error.new('the words'))).to eq('Lalabase::Llm::Provider::Error')
        expect(described_class.error_kind(Faraday::TimeoutError.new('the words'))).to eq('Faraday::TimeoutError')
      end
    end

    describe 'the words of the provider' do
      {
        'an error object with a message (OpenAI, Google)' => { 'error' => { 'message' => 'no such model' } },
        'an error that is the sentence itself' => { 'error' => 'no such model' },
        'a message at the top (Mistral, vLLM)' => { 'message' => 'no such model' },
        'a detail at the top (FastAPI)' => { 'detail' => 'no such model' },
        'a message at the top beside an error that holds no sentence' =>
          { 'error' => { 'code' => 5 }, 'message' => 'no such model' },
        'the same as text that was not parsed yet' => '{"error":{"message":"no such model"}}',
        'a list that holds the error (a stream of Google)' => [{ 'error' => { 'message' => 'no such model' } }]
      }.each do |shape, body|
        it "are read from #{shape}" do
          expect(error_for(404, body).message).to end_with('HTTP 404: no such model')
        end
      end

      # A refused parameter comes as a list: FastAPI answers with it as the `detail`,
      # Mistral with the same one level down, in its `message`. An entry names the field
      # (`loc`) and what is wrong with it (`msg`), and repeats the value that was sent
      # (`input`): that is the request, and it stays out of a message that is logged.
      describe 'from the list of a validation' do
        entries = [
          { 'type' => 'less_than_equal', 'loc' => %w[body max_tokens], 'msg' => 'Input should be at most 4096',
            'input' => 8000 },
          { 'type' => 'string_type', 'loc' => ['body', 'messages', 0, 'content'], 'msg' => 'Input should be a string',
            'input' => 'what somebody wrote' }
        ]

        {
          'a detail at the top (FastAPI)' => { 'detail' => entries },
          'a detail in the message (Mistral)' => { 'object' => 'error', 'message' => { 'detail' => entries } },
          'a detail in the error' => { 'error' => { 'detail' => entries } }
        }.each do |shape, body|
          it "name the fields and what is wrong with them, never the value: #{shape}" do
            expect(error_for(422, body).message)
              .to eq('base HTTP 422: body.max_tokens: Input should be at most 4096; ' \
                     'body.messages.0.content: Input should be a string')
          end
        end

        it 'are the sentence alone where an entry names no field, and nothing where it holds no sentence' do
          expect(error_for(422, { 'detail' => [{ 'msg' => 'Extra inputs' }, { 'loc' => ['body'] }, 'text', nil] }).message)
            .to eq('base HTTP 422: Extra inputs')
          expect(error_for(422, { 'detail' => [{ 'loc' => ['body'], 'input' => 'what somebody wrote' }] }).message)
            .to eq('base HTTP 422')
        end

        it 'are never taken from an endpoint a customer typed' do
          expect(error_for(422, { 'detail' => entries }, uri_base: 'https://llm.example.com/v1').message)
            .to eq('base HTTP 422')
        end
      end

      it 'are the body itself when it is no JSON, cut' do
        message = error_for(502, "<html>#{'x' * 500}</html>").message

        expect(message).to start_with('base HTTP 502: <html>xxx')
        expect(message.length).to be <= 'base HTTP 502: '.length + described_class::HTTP_ERROR_WORDS_LIMIT
      end

      it 'are cut when the provider writes a page of them: a sentence fits, a page does not' do
        message = error_for(400, { 'error' => { 'message' => 'y' * 5000 } }).message

        expect(message.length).to eq('base HTTP 400: '.length + described_class::HTTP_ERROR_WORDS_LIMIT)
        expect(described_class::HTTP_ERROR_WORDS_LIMIT).to be_between(100, 300)
      end

      it 'are left out when there are none: no colon without a sentence' do
        expect([nil, '', '   ', {}, { 'error' => {} }, { 'error' => { 'message' => nil } }, []]
                 .map { |body| error_for(503, body).message }.uniq).to eq(['base HTTP 503'])
      end

      it 'are read without raising from a body of any shape' do
        bodies = [42, true, [1, 2], [[]], { 'error' => 7 }, { 'error' => ['a'] }, { 'error' => { 'message' => { 'a' => 1 } } },
                  "\xFF\xFE".dup.force_encoding('UTF-8')]

        expect { bodies.each { |body| error_for(400, body).message } }.not_to raise_error
      end

      # The parser raises an encoding error, not a parse error, for text in an
      # encoding it cannot convert (a gateway page that names UTF-7, UTF-16 cut in
      # the middle of a character).
      it 'are read without raising from text in an encoding the parser cannot convert' do
        bodies = ['+AHs-'.dup.force_encoding('UTF-7'), "\xFF\xFE{".dup.force_encoding('UTF-16LE')]
        bodies.each { |body| expect { JSON.parse(body) }.to raise_error(EncodingError) }

        expect(bodies.map { |body| error_for(502, body).class }.uniq).to eq([described_class::Error])
        expect(bodies.map { |body| error_for(502, body).message }).to all(start_with('base HTTP 502'))
      end

      # The message is a line of a log and the value of a column
      # (embedding_creation_error): a line break in it writes a second log line in
      # the provider's words, and PostgreSQL refuses a NUL.
      it 'are one line without control characters, whatever the provider sent' do
        # U+009B and U+0090 are C1 controls that no squish takes: only the class does.
        sentence = "bad \u0000 input\r\nsecond line\twith\u0007a bell\u001b[31m and\u007Fa delete\u0085next" \
                   "\u009B31mline\u0090end"

        expect(error_for(400, { 'error' => { 'message' => sentence } }).message)
          .to eq('base HTTP 400: bad input second line with a bell [31m and a delete next 31mline end')
        expect(error_for(502, "a page\nof two lines\u0000").message).to eq('base HTTP 502: a page of two lines')
      end

      # Characters that draw nothing and change how a line reads: an override of
      # the writing direction turns the rest of a log line around, a zero-width
      # character hides inside a word. They are left out, not turned into a space.
      it 'carry no character that only steers the display' do
        sentence = "no acc\u200Bess \u202Eto ledom\u202C for \u2066you\u2069\uFEFF \u200Eand a soft\u00ADhyphen"

        expect(error_for(403, { 'error' => { 'message' => sentence } }).message)
          .to eq('base HTTP 403: no access to ledom for you and a softhyphen')
      end

      # A stream hands the wrapper the first piece of an answer only.
      it 'are left out when the body is a piece of JSON that does not parse' do
        pieces = ['{"error":{"message":', '[{"error"', '  {"error": {"mess']

        expect(pieces.map { |body| error_for(404, body).message }.uniq).to eq(['base HTTP 404'])
        expect(error_for(404, 'no JSON at all {').message).to eq('base HTTP 404: no JSON at all {')
        expect(error_for(404, { 'error' => { 'message' => '[gpt-x] is no model of this account' } }).message)
          .to eq('base HTTP 404: [gpt-x] is no model of this account')
      end

      # OpenAI answers a key it does not take with the key's first and last characters
      # in its sentence. The error of a 401 is logged by every caller, and what it
      # means needs no sentence: the key was not taken.
      it 'are left out for a 401: what a provider writes about a key can quote the key' do
        sentence = 'Incorrect API key provided: sk-proj-********abcd. You can find your API key at the dashboard.'

        expect(error_for(401, { 'error' => { 'message' => sentence } }).message).to eq('base HTTP 401')
        expect(error_for(403, { 'error' => { 'message' => 'the key may not use this region' } }).message)
          .to eq('base HTTP 403: the key may not use this region')
      end

      # Provider#customer_endpoint?: the words of an endpoint somebody typed are not
      # shown, and a message reaches pages (the flash of "ask the AI" prints it). So
      # the error of such an endpoint carries the status and nothing the endpoint wrote.
      it 'are never taken from an endpoint a customer typed' do
        typed = error_for(404, { 'error' => { 'message' => 'what the endpoint wrote' } },
                          uri_base: 'https://llm.example.com/v1')

        expect(typed.message).to eq('base HTTP 404')
      end

      it "are taken from an operator's endpoint" do
        operators = error_for(404, { 'error' => { 'message' => 'no such model' } },
                              uri_base: 'https://llm.example.com/v1', operator_endpoint: true)

        expect(operators.message).to eq('base HTTP 404: no such model')
      end
    end
  end

  describe '#provider_name (instance delegation)' do
    # Catches the mutation: someone removes `delegate :provider_name, to: :class`
    # and the instance method silently returns nil or raises.
    it 'delegates to the class method' do
      subclass = stub_const('Lalabase::Llm::FooBarProvider', Class.new(described_class))
      expect(subclass.new(api_key: 'k').provider_name).to eq('foo_bar')
    end
  end

  describe '#effective_provider_name (attribution / provenance name, S2)' do
    # provider_name is the ROUTING key; effective_provider_name is the display name
    # attribution/provenance/Art. 13 must carry — distinct concerns that must not merge.
    it 'returns the configured display name when the Factory injected one from the credential' do
      subclass = stub_const('Lalabase::Llm::FooBarProvider', Class.new(described_class))
      provider = subclass.new(api_key: 'k', provider_name: 'Mistral EU')
      expect(provider.effective_provider_name).to eq('Mistral EU')
      expect(provider.provider_name).to eq('foo_bar') # routing key unchanged
    end

    it 'falls back to the routing key when nothing is configured (honest, not misleading)' do
      subclass = stub_const('Lalabase::Llm::FooBarProvider', Class.new(described_class))
      expect(subclass.new(api_key: 'k').effective_provider_name).to eq('foo_bar')
    end
  end

  describe '#split_system (protected helper)' do
    # We test via send because the helper is used by AnthropicProvider and is the
    # single point where provider-neutral messages get adapted to Claude's API shape.
    # Any mutation here breaks Anthropic chat completely.
    let(:helper) { described_class.new(api_key: 'k') }

    it 'extracts a single system message' do
      sys, conv = helper.send(:split_system, [
                                { role: 'system', content: 'You are helpful.' },
                                { role: 'user',   content: 'Hi' }
                              ])
      expect(sys).to eq('You are helpful.')
      expect(conv).to eq([{ role: 'user', content: 'Hi' }])
    end

    it 'concatenates multiple system messages with double newline' do
      sys, conv = helper.send(:split_system, [
                                { role: 'system', content: 'Part A' },
                                { role: 'system', content: 'Part B' },
                                { role: 'user',   content: 'Hi' }
                              ])
      expect(sys).to eq("Part A\n\nPart B")
      expect(conv).to eq([{ role: 'user', content: 'Hi' }])
    end

    it 'returns nil for empty system when none present' do
      sys, conv = helper.send(:split_system, [{ role: 'user', content: 'Hi' }])
      expect(sys).to be_nil
      expect(conv).to eq([{ role: 'user', content: 'Hi' }])
    end

    it 'treats role as string-comparable (symbol or string)' do
      sys, = helper.send(:split_system, [{ role: :system, content: 'X' },
                                         { role: 'user', content: 'Y' }])
      expect(sys).to eq('X')
    end

    # Turn-based APIs (Anthropic messages, Gemini contents) reject a request
    # without a single conversation turn. A system-only caller means "this is
    # the whole prompt" — the helper carries that intent as the one user turn
    # instead of producing an empty conversation (production 400, 2026-08-02).
    it 'folds a system-only input into a single user turn (no system prompt left)' do
      sys, conv = helper.send(:split_system, [{ role: 'system', content: 'Do X.' }])
      expect(sys).to be_nil
      expect(conv).to eq([{ role: 'user', content: 'Do X.' }])
    end

    it 'joins multiple system-only messages before folding' do
      sys, conv = helper.send(:split_system, [{ role: 'system', content: 'A' },
                                              { role: 'system', content: 'B' }])
      expect(sys).to be_nil
      expect(conv).to eq([{ role: 'user', content: "A\n\nB" }])
    end

    it 'leaves a fully empty input untouched (no invented turn)' do
      # Deliberate boundary: with no content there is no intent to carry — an
      # empty list stays empty. Rejecting it loudly is the normaliser seam's
      # job (PR 2), not this helper's.
      sys, conv = helper.send(:split_system, [])
      expect(sys).to be_nil
      expect(conv).to eq([])
    end
  end

  # What a page that every member reads says about an error of a provider. The
  # message of such an error is for the log: it holds the provider's own sentence
  # (which can name the account of an access the reader knows nothing of), the
  # answer of a token endpoint, or the id of a credential.
  describe '.error_for_readers' do
    let(:words) { 'Rate limit reached in organization org-OPERATOR123 on tokens per min' }

    it 'is a sentence of our own with the status for an error made from an answer' do
      error = described_class::RateLimitError.new("openai HTTP 429: #{words}", http_status: 429)

      %i[de en].each do |locale|
        sentence = I18n.with_locale(locale) { described_class.error_for_readers(error) }

        expect(sentence).to eq(I18n.t('services.llm.error_for_readers.answered', status: 429, locale: locale))
        expect(sentence).to include('HTTP 429')
        expect(sentence).not_to include('org-OPERATOR123')
      end
      expect(%i[de en].map { |locale| I18n.t('services.llm.error_for_readers.answered', status: 429, locale: locale) }.uniq.size)
        .to eq(2)
    end

    it 'is a sentence without a number for an error of a provider that came without a status' do
      errors = [
        described_class::AuthError.new("google token mint failed: #{words}"),
        described_class::Error.new("OpenAI returned empty content: #{words}"),
        Lalabase::Llm::Factory::MissingCredentialError.new('No active credential configured for provider "openai"')
      ]

      %i[de en].each do |locale|
        sentences = I18n.with_locale(locale) { errors.map { |error| described_class.error_for_readers(error) } }

        expect(sentences.uniq).to eq([I18n.t('services.llm.error_for_readers.failed', locale: locale)])
        expect(sentences.join).not_to match(/org-OPERATOR123|credential|token mint|HTTP/)
      end
      expect(%i[de en].map { |locale| I18n.t('services.llm.error_for_readers.failed', locale: locale) }.uniq.size).to eq(2)
    end

    it 'is nil for an error that is none of a provider: the caller keeps its own text' do
      expect([StandardError.new('boom'), Faraday::ConnectionFailed.new('refused'), ActiveRecord::RecordInvalid.new]
        .map { |error| described_class.error_for_readers(error) }).to eq([nil, nil, nil])
    end
  end
end
