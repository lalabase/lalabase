# frozen_string_literal: true

# A declaration about a particular version of an access. Never copy or hash
# the key. Even an UPDATE that bypasses Active Record makes a new row version.
# Entry point: describe, change, current
module Embeddings
  class Lifecycle
    class Attestation
      OMITTED = Object.new.freeze

      def initialize(organisation_id:, credential_id:)
        raise Refused, :own_access unless Lifecycle.uuid?(credential_id)

        @key = "binding:#{organisation_id}:#{credential_id}"
        @retained_key = "standard:#{organisation_id}:#{credential_id}"
        @credential_id = credential_id
      end

      # A space only stores the id of a system credential. When the package
      # is removed, remember the version that could read its vectors. Never
      # replace this evidence with a later, unconfirmed version of the row.
      def retain
        return if retained

        proof = current
        Register.write(@retained_key, { revision: access.revision, account_id: proof&.fetch('account_id'),
                                        deployment: proof&.fetch('deployment') })
      end

      def retained_access?
        return true unless retained
        return retained['revision'] == access.revision && !saved unless retained['account_id']

        proof = current
        proof && proof['account_id'] == retained['account_id'] && proof['deployment'] == retained['deployment']
      end

      def describe
        credential = access
        raise Refused, :invalid_access unless ADAPTERS.include?(credential.provider) && credential.access_token.present?
        raise Refused, :invalid_recipient if credential.effective_api_base.to_s.include?(credential.access_token)

        deployment = Target.deployment(provider: credential.provider, api_base: credential.effective_api_base,
                                       provider_organization_id: credential.organization_id, region: credential.region,
                                       config: credential.additional_config || {})
        check_names!(deployment, credential.access_token)
        { credential_id: @credential_id, deployment:, revision: credential.revision, previous_id: saved&.fetch('id') }
      rescue ActiveRecord::Encryption::Errors::Decryption, URI::InvalidURIError, NoMethodError, TypeError
        raise Refused.new(:invalid_access), cause: nil
      end

      # Called under the installation lock and the organisation lock.
      def change(action:, actor_id:, account_id: nil, same_account: false, tokens_per_input: OMITTED, **given)
        raise Refused, :stale if (action != :declare) && !(saved && saved['account_id'] == account_id)

        raise Refused, :revoked if action == :confirm && saved['revoked']
        raise Refused, :invalid_arguments if action == :declare && (account_id || same_account)

        if action == :revoke
          raise Refused, :stale unless given == { previous_id: saved.fetch('id') }
          raise Refused, :revoked if saved['revoked']

          proof = saved.merge('revoked' => true)
        else
          facts = describe
          raise Refused, :stale unless facts.except(:credential_id) == given
          raise Refused, :same_account_required if action == :confirm && same_account != true

          account_id = SecureRandom.uuid if action == :declare
          # A rotated key can keep the guarantee of its deployment.
          # The same account on a different deployment cannot.
          tokens_per_input = saved.fetch('tokens_per_input') if action == :confirm && tokens_per_input.equal?(OMITTED) && saved['deployment'] == facts[:deployment]
          raise Refused, :unbounded unless tokens_per_input.is_a?(Integer) && tokens_per_input.between?(1, 2**31 - 1)

          proof = facts.stringify_keys.merge('account_id' => account_id, 'tokens_per_input' => tokens_per_input)
        end
        proof = proof.merge('id' => SecureRandom.uuid, 'actor_id' => actor_id, 'action' => action)
        Register.write(@key, proof)
        # A first declaration can establish the account only while the
        # retained version itself is still available for inspection.
        if action == :declare && retained && !retained['account_id'] && retained['revision'] == proof['revision']
          binding = proof.slice('account_id', 'deployment')
          Register.write(@retained_key, retained.merge(binding))
        end
        proof
      end

      def current
        return unless saved && !saved['revoked'] && saved['revision'] == access.revision

        saved
      rescue Refused
        nil
      end

      private

      def retained
        @retained ||= Register.read(@retained_key)
      end

      def saved
        @saved ||= Register.read(@key)
      end

      def check_names!(deployment, token)
        names = deployment.values_at('provider_organization_id', 'project_id', 'region', 'location').compact
        valid = names.all? { |name| name.is_a?(String) && name.match?(/\A(?!sk-|AIza)[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z/) && !name.include?(token) }
        raise Refused, :invalid_recipient unless valid
      end

      # Refuse across transaction-id epochs, including after a wrap to a
      # previously used xmin. A dump/restore also needs a fresh declaration.
      def access
        @access ||= begin
          revision = Arel.sql(<<~SQL.squish)
            concat_ws('/', tableoid, xmin, ctid, floor(pg_snapshot_xmax(pg_current_snapshot())::text::numeric / 4294967296)) AS revision
          SQL
          AiCredential.select('ai_credentials.*', revision).find_by(id: @credential_id) || raise(Refused, :invalid_access)
        end
      end
    end
  end
end
