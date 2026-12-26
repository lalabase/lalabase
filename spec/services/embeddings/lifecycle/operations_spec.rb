# frozen_string_literal: true

require 'rails_helper'

require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'local maintenance', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'

  it 'requires an attestation of the current row even for a callback-free rotation' do
    proof = attest
    original = live.resolve.proposal
    expect(original.recipient.fetch('account_id')).to eq(proof.fetch(:account_id))
    credential.update_column(:access_token, wire.key('rotated'))
    expect(live.resolve.proposal.recipient.fetch('account_id')).to be_nil
    fresh = run_action(:inspect_access, credential_id: credential.id)
    confirmed = run_action(:confirm, **fresh, account_id: proof.fetch(:account_id), same_account: true)
    expect(live.resolve.proposal).to eq(original)
    run_action(:revoke, credential_id: credential.id, account_id: proof.fetch(:account_id), previous_id: confirmed[:id])
    expect(live.resolve.proposal.recipient.fetch('account_id')).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'requires an installation limit and a separate explicit release' do
    attest
    plan = run_action(:plan, **target)
    expect_refusal(:no_ceiling) { run_action(:approve, offer: plan.fetch(:offer)) }
    run_action(:ceiling, limit: 500)
    expect_refusal(:closed) { operations.call(action: :approve, **identity, offer: plan.fetch(:offer)) }
    expect(counts).to eq([0, 0])
    expect(wire.calls).to be_empty
    expect(messages_for_job).to be_empty
  end

  it 'refuses a stale receipt, an inactive operator and a changed deployment' do
    permit
    approved = approve_plan
    started = transition(:start, approved)
    expect_refusal(:stale) { transition(:start, approved) }
    paused = transition(:pause, started, reason: 'operator')
    credential.update_column(:region, 'us')
    expect_refusal { transition(:resume, paused) }
    operator.update_column(:active, false)
    expect_refusal(:unauthorized) { transition(:abort, paused, reason: 'operator') }
    expect(live.resolve.order).to eq(paused)
    expect(wire.calls).to be_empty
    journal = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value)
    expect(journal.map { |value| JSON.parse(value)['result'] }).to include('unauthorized', 'stale')
    expect(journal.join).not_to include(credential.access_token)
  end

  it 'takes an independent read-only snapshot for every tenant and keeps unknown prices separate' do
    credential.update_column(:embedding_cost_per_1m_cents, nil)
    create(:project_capability, project:, description: 'never print this text')
    create(:organisation, ai_enabled: false)
    clear_enqueued_jobs
    observed = []
    audit = ->(*args) { observed << args.last[:sql] }
    next_operation
    report = ActiveSupport::Notifications.subscribed(audit, 'sql.active_record') { described_class::Overview.call { next_operation } }
    expect(observed.grep(/\A\s*(INSERT|UPDATE|DELETE|TRUNCATE|ALTER|CREATE)/i)).to be_empty
    expect(observed.grep(/SET TRANSACTION READ ONLY/).size).to eq(2)
    expect(report[:totals].dig(:operator, :unknown_prices)).to eq(1)
    expect(report[:totals].dig(:operator, :known_micro_eur)).to be_nil
    expect(report.to_json).not_to include('never print this text')
    next_operation
    expect(described_class::Overview.call { next_operation }).to eq(report)
    expect(wire.calls).to be_empty
    expect(enqueued_jobs).to be_empty
  end

  it 'requires a fresh role at confirmation and another check on start' do
    first_activation
    other = publish('changed')
    review = described_class::Review.new(organisation_id: org.id, authority: verified)
    check = review.check(organisation: org, user: admin, package: other)
    expect(check.token).to be_present
    membership.update_column(:active, false)
    expect(review.decide(organisation: org, user: admin, package: other, token: check.token).state).to eq(:refused)
    membership.update_column(:active, true)
    order = customer_order(other)
    membership.update_column(:active, false)
    expect_refusal(:unauthorized) { transition(:start, order) }
    expect(wire.calls).to be_empty
  end

  it 'cannot use another tenant, another access or its own unverified access' do
    permit
    different = create(:organisation, ai_package: package, ai_package_tier_key: 'fast')
    expect(verified.binding(organisation: different, package:, credential:)).to be_nil
    expect(verified.binding(organisation: org, package:, credential: create(:ai_credential))).to be_nil
    expect_refusal(:own_access) { run_action(:plan, **target.merge(package_id: nil, tier_key: nil)) }
    offer = run_action(:plan, **target).fetch(:offer)
    expect_refusal(:invalid_offer) { run_action(:approve, organisation_id: different.id, offer:) }
    expect_refusal(:invalid_offer) { run_action(:approve, operator_id: create(:beuser).id, offer:) }
    expect(wire.calls).to be_empty
  end

  %w[en de].each do |language|
    it "keeps the maintenance boundary closed and reports errors in #{language}" do
      invoke = lambda do |action, args, expected|
        output = StringIO.new
        next_operation
        code = described_class::Console.call(action:, locale: language, input: StringIO.new(args.to_json), output:)
        expect(code).to eq(expected)
        expect(output.string).not_to include(credential.access_token)
        JSON.parse(output.string)
      end
      expect(invoke.call(:plan, {}, 64)['summary']).to eq(I18n.t!('embedding_operations.usage', locale: language))
      access = invoke.call(:inspect_access, identity.merge(credential_id: credential.id), 0)
      invoke.call(:declare, identity.merge(access.except('summary')).merge(tokens_per_input: 1000), 0)
      invoke.call(:ceiling, identity.merge(limit: 500), 0)
      plan = invoke.call(:plan, identity.merge(target), 0)
      approval = identity.merge(offer: plan.fetch('offer'))
      expect(invoke.call(:approve, approval, 1)['reason']).to eq('closed')
      invoke.call(:approve, approval.merge(release: true), 64)
      expect(counts).to eq([0, 0])
      expect(wire.calls).to be_empty
      expect(messages_for_job).to be_empty
    end
  end

  it 'requires the last proof for revocation and an explicit same-account decision for a rotation' do
    proof = attest
    credential.update!(access_token: wire.key('rotated'))
    current = run_action(:inspect_access, credential_id: credential.id)
    expect_refusal(:same_account_required) { run_action(:confirm, **current, account_id: proof[:account_id]) }
    run_action(:confirm, **current, account_id: proof[:account_id], same_account: true)
    expect_refusal(:stale) do
      run_action(:revoke, credential_id: credential.id, account_id: proof[:account_id], previous_id: proof[:id])
    end
    run_action(:ceiling, limit: 500)
    create(:project_capability, project:, description: 'rotation example')
    start_build
    perform_build
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first rotated]])
  end

  it 'invalidates even a restored deployment after changes through different database write paths' do
    proof = attest
    changes = [
      -> { credential.update!(organization_id: 'changed') },
      -> { credential.update_columns(api_base: 'https://vectors.example.com/v2') },
      -> { AiCredential.where(id: credential.id).update_all(region: 'us') },
      -> { db.execute("UPDATE ai_credentials SET region='eu' WHERE id=#{db.quote(credential.id)}") },
      -> { credential.reload.encrypt }
    ]
    changes.each do |edit|
      edit.call
      expect(live.resolve.proposal.recipient['account_id']).to be_nil
      access = run_action(:inspect_access, credential_id: credential.id)
      run_action(:confirm, **access, account_id: proof[:account_id], same_account: true, tokens_per_input: 1000)
      expect(live.resolve.proposal.recipient['account_id']).to eq(proof[:account_id])
    end
    expect(wire.calls).to be_empty
  end

  context 'with a Vertex deployment' do
    include_context 'native access', 'google'

    %w[project_id location].each do |field|
      it "withholds even OAuth after a change of #{field}" do
        permit
        create(:project_capability, project:, description: 'location example')
        start_build
        expect(live.resolve(outlook: true).outlook.fetch(:build).reason).to be_nil
        next_operation
        value = field == 'project_id' ? 'changed' : 'us-central1'
        credential.update_column(:additional_config, credential.additional_config.merge(field => value))
        expect(live.resolve(outlook: true).outlook.fetch(:build).reason).to be_present
        perform_build
        expect(wire.calls).to be_empty
        expect(live.resolve.order.reserved_units).to eq(0)
      end
    end
  end

  it 'announces missing items in the plan and never quotes an unknown tariff' do
    permit
    create(:project_capability, project:, description: 'new input')
    volume = run_action(:plan, **target).fetch(:volume)
    expect(volume.fetch(:gaps)).to eq('ProjectCapability' => 1)
    credential.update_column(:embedding_cost_per_1m_cents, nil)
    attest
    expect_refusal(:unpriced) { run_action(:plan, **target) }
    expect(counts).to eq([0, 0])
  end

  it 'does not use a declaration on another credential with an identical model' do
    first_activation
    second = create(:ai_credential, :openai_compatible, :eu_company, :not_metered, region: 'eu', access_token: wire.key('second'),
                                                                                   embedding_cost_per_1m_cents: 2, api_base: credential.api_base)
    other = publish('first', access: second)
    run_action(:ceiling, limit: 1000)
    expect_refusal(:unknown) { approve_plan(kind: 'operator', package_id: other.id) }
    access = run_action(:inspect_access, credential_id: second.id)
    run_action(:declare, **access, tokens_per_input: 1000)
    create(:project_capability, project:, description: 'another access')
    start_build(kind: 'operator', package_id: other.id)
    decision = live.resolve
    expect(decision.approved.recipient['account_id']).not_to eq(decision.active.recipient['account_id'])
    perform_build
    hand_over(live.resolve.order)
    expect(wire.calls).to eq([%w[POST vectors.example.com /v1/embeddings first second]])
    expect(org.ai_usages).to be_empty
  end

  it 'keeps unpriced own access out of operator sums and reports exhausted search quota' do
    credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
    org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    own = create(:organisation, ai_package: nil, embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    next_operation
    result = described_class::Overview.call { next_operation }
    expect(result[:organisations].find { |row| row[:organisation_id] == org.id }).to include(semantic: false, payer: :operator)
    expect(result[:organisations].find { |row| row[:organisation_id] == own.id }).to include(payer: :own, estimate: nil)
    expect(result[:totals][:own]).to include(unknown_prices: 1, known_micro_eur: nil)
    expect(wire.calls).to be_empty
  end

  it 'rejects a second claimed actor at the process boundary' do
    access = run_action(:inspect_access, credential_id: credential.id)
    data = identity.merge(access, tokens_per_input: 1000, actor_id: 'invented text')
    output = StringIO.new
    result = described_class::Console.call(action: :declare, input: StringIO.new(data.to_json), output:, locale: :en)
    expect(result).to eq(64)
    expect(SystemSetting.where("key LIKE 'embedding_operations:%'").pluck(:value).join).not_to include('invented text')
    expect(live.resolve.proposal.recipient['account_id']).to be_nil
  end

  it 'never restores an outstanding route by confirming a revoked proof' do
    first_activation
    create(:project_capability, project:, description: 'old request')
    order = transition(:start, customer_order)
    observe_during_transfer do
      account_id = live.resolve.approved.recipient.fetch('account_id')
      current = run_action(:inspect_access, credential_id: credential.id)
      run_action(:revoke, account_id:, credential_id: credential.id, previous_id: current.fetch(:previous_id))
      revoked = run_action(:inspect_access, credential_id: credential.id)
      expect_refusal(:revoked) { run_action(:confirm, **revoked, account_id:, same_account: true) }
      run_action(:declare, **revoked, tokens_per_input: 1000)
    end
    expect(stored(order.target_generation_id, type: 'ProjectCapability')).to be_empty
    expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
  end

  it 'distinguishes a permitted next action from authority to execute it' do
    permit
    approved = approve_plan
    expect(live.resolve(outlook: true).action).to eq(:start)
    expect_refusal(:unauthorized) { live.execute(:start, actor: operator, order: approved) }
    started = transition(:start, approved)
    expect(live.resolve(outlook: true).action).to eq(:ready)
    transition(:ready, started)
    expect(live.resolve(outlook: true).action).to eq(:complete)
  end

  it 'journals the plan and the actual final receipt even after a repeated command' do
    permit
    started = start_build
    ready = transition(:ready, started)
    transition(:complete, ready)
    expect_refusal(:stale) { transition(:complete, ready) }
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").order(:created_at).pluck(:value).map { |json| JSON.parse(json) }
    expect(events.pluck('action')).to include('inspect_access', 'plan')
    expect(events.last.dig('actual', 'state')).to eq('completed')
    expect(events.last.dig('expected', 'state')).to eq('ready')
    expect(events.to_json).not_to include(credential.access_token, 'price_basis')
  end

  context 'with a repository inventory' do
    let(:repo) { create(:project_repository, project:) }
    let(:index) { ProjectIndex.find_by!(project_repository: repo) }

    def scan(commit)
      create(:project_index_run, project_repository: repo, status: 'ready', incremental: false, commit_sha: commit, files_count: 1, symbols_added: 1)
    end

    before do
      permit
      indexed_symbol(repo:)
      index.update!(layer_1_files_total: 1, layer_1_files_done: 1, last_indexed_at: Time.current)
      scan('a' * 40)
    end

    it 'does not approve a repository without a current full scan, even at the same commit' do
      index.update!(last_indexed_at: Time.current)
      expect_refusal(:unverified) { approve_plan }
      ProjectIndexRun.where(project_repository: repo).delete_all
      expect_refusal(:unverified) { approve_plan }
      expect(live.resolve.order).to be_nil
      expect(wire.calls).to be_empty
    end

    %i[ready complete].each do |action|
      it "requires a matching full scan at #{action} even if the last delta was never logged" do
        transition(:start, approve_plan)
        perform_build
        order = live.resolve.order
        order = transition(:ready, order) if action == :complete
        next_operation
        Lalabase::Indexer::SymbolPersistence.swap(index:, file_paths: ['README.md'], base: 'a' * 40) do
          { status: 'ready', layer_1_status: 'ready', last_indexed_commit: 'b' * 40, last_indexed_at: Time.current }
        end
        expect(index.reload.last_indexed_commit).to eq('b' * 40)
        expect_refusal(:unverified) { transition(action, order) }
        expect(live.resolve.order).to eq(order)
        create(:project_index_run, project_repository: repo, status: 'ready', trigger: 'push', incremental: true,
                                   commit_sha: 'b' * 40, files_count: 1, symbols_added: 0)
        expect_refusal(:unverified) { transition(action, order) }
        scan('b' * 40)
        expect(transition(action, order).state).to eq(action == :ready ? 'ready' : 'completed')
        expect(wire.calls.size).to eq(1)
      end
    end
  end

  def console_task(name, data, expected, *args)
    next_operation
    task = Rake::Task["embeddings:operations:#{name}"]
    task.reenable
    previous = [$stdin, $stdout]
    $stdin = StringIO.new(data.to_json)
    $stdout = StringIO.new
    code = begin
      task.invoke(*args)
      0
    rescue SystemExit => e
      e.status
    end
    expect(code).to eq(expected)
    result = JSON.parse($stdout.string)
    summary = { 1 => :refused, 64 => :usage }.fetch(code, name)
    expect(result['summary']).to eq(I18n.t!("embedding_operations.#{summary}", locale: ENV.fetch('LOCALE')))
    expect($stdout.string).not_to include(credential.access_token, 'private source')
    result.except('summary').symbolize_keys
  ensure
    $stdin, $stdout = previous if previous
  end

  %w[en de].each do |language|
    it "runs every local task through JSON in #{language} and refuses to advance even valid orders" do
      previous = ENV['LOCALE']
      ENV['LOCALE'] = language
      Rails.application.load_tasks unless Rake::Task.task_defined?('embeddings:operations:estimate')
      console_task(:estimate, {}, 0)
      console_task(:ceiling, identity.merge(limit: 500), 64, 'extra')
      access = console_task(:inspect_access, identity.merge(credential_id: credential.id), 0)
      proof = console_task(:declare, identity.merge(access, tokens_per_input: 1000), 0)
      console_task(:ceiling, identity.merge(limit: 500), 0)
      plan = console_task(:plan, identity.merge(target), 0)
      expect(console_task(:approve, identity.merge(offer: plan.fetch(:offer)), 1)[:reason]).to eq('closed')
      closed = lambda do |action, order, **opts|
        result = console_task(action, identity.merge(order:, **opts), 1)
        expect(result[:reason]).to eq('closed')
      end
      order = approve_plan
      closed.call(:start, order)
      closed.call(:abort, order, reason: 'operator')
      building = transition(:start, order)
      closed.call(:pause, building, reason: 'operator')
      closed.call(:ready, building)
      ready = transition(:ready, building)
      closed.call(:complete, ready)
      create(:project_capability, project:, description: 'private source')
      transition(:resume, ready)
      wire.on_request = ->(_) { raise Net::ReadTimeout }
      perform_build
      pending = console_task(:status, identity, 0).fetch(:order)
      batch_id = pending.fetch('inflight_batch').fetch('id')
      closed.call(:settle, pending, batch_id:, tokens: 0)
      settled = transition(:settle, pending, batch_id:, tokens: 0)
      closed.call(:resume, settled)
      current = console_task(:inspect_access, identity.merge(credential_id: credential.id), 0)
      confirmed = console_task(:confirm, identity.merge(current, account_id: proof[:account_id], same_account: true), 0)
      console_task(:revoke, identity.merge(credential_id: credential.id, account_id: proof[:account_id], previous_id: confirmed[:id]), 0)
      expect(wire.calls.size).to eq(1)
      expect(messages_for_job.size).to eq(2)
    ensure
      previous ? ENV['LOCALE'] = previous : ENV.delete('LOCALE')
    end
  end

  it 'never prints credentials embedded in current or historical model names' do
    model = "bad-#{credential.access_token}"
    package.update_column(:embedding_model, model)
    create(:content_embedding, organisation: org, embeddable: ticket_text('sample'), embedding_model: model)
    next_operation
    result = described_class::Overview.call { next_operation }
    expect(result.to_json.include?(credential.access_token)).to be(false)
    expect(result[:organisations].sole[:reasons]).to include(:invalid_model)
    expect(wire.calls).to be_empty
  end

  context 'with an incompatible OpenAI dimension' do
    include_context 'native access', 'openai'

    it 'keeps an invalid model profile out of installation totals' do
      permit
      package.update_columns(embedding_dims: 3072, embedding_model: 'text-embedding-3-small')
      expect_refusal(:invalid_profile) { run_action(:plan, **target) }
      next_operation
      report = described_class::Overview.call { next_operation }
      row = report[:organisations].sole
      expect(row[:reasons]).to include(:invalid_profile)
      expect(row).to include(payer: :invalid, estimate: nil)
    end
  end

  it 'reads the receipt and outstanding requests in a single status snapshot' do
    permit
    order = start_build
    worker = described_class::Authority::Verified.new(organisation_id: org.id, release:, worker: described_class::Place.for(order))
    reserved = described_class.new(organisation_id: org.id, authority: worker).execute(:reserve, actor: operator, order:, units: 1, largest: 3)
    read = Queue.new
    proceed = Queue.new
    allow_any_instance_of(described_class::Status).to receive(:report).and_wrap_original do |original|
      original.call.tap do
        read << true
        Timeout.timeout(10) { proceed.pop }
      end
    end
    viewer, pid = in_thread(:status) { operations.call(action: :status, **identity, release:) }
    Timeout.timeout(10) { read.pop }
    transition(:settle, reserved, batch_id: reserved.inflight_batch.fetch('id'), tokens: 0)
    proceed << true
    view = values_of(viewer).sole
    expect(view[:order]).to eq(reserved)
    expect(view[:unsettled]).to eq([reserved])
  ensure
    stop([viewer], [pid], proceed)
  end

  it 'refuses a corrupted provider name before inspecting or recording deployment details' do
    credential.update_column(:provider, credential.access_token)
    expect_refusal(:invalid_access) { run_action(:inspect_access, credential_id: credential.id) }
    expect(SystemSetting.pluck(:value).join.include?(credential.access_token)).to be(false)
    expect(wire.calls).to be_empty
  end

  it 'classifies a missing personal key as an invalid selection' do
    missing = create(:organisation, ai_package: nil, embedding_provider: 'openai', embedding_access_token: wire.key('own'))
    missing.update_columns(embedding_access_token: nil, embedding_model: 'text-embedding-3-small')
    next_operation
    result = described_class::Overview.call { next_operation }
    row = result[:organisations].find { |item| item[:organisation_id] == missing.id }
    expect(row).to include(payer: :invalid, estimate: nil, semantic: false)
    expect(row[:reasons]).not_to be_empty
    expect(wire.calls).to be_empty
  end

  it 'journals the supplied receipt on a refused command from a deactivated operator' do
    permit
    approved = approve_plan
    operator.update_column(:active, false)
    expect_refusal(:unauthorized) { transition(:start, approved.as_json) }
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value).map { |value| JSON.parse(value) }
    refusal = events.select { |event| event['result'] == 'unauthorized' }.sole
    expect(refusal['expected']).to include('id' => approved.id, 'state' => 'approved', 'attempt' => 0)
    expect(refusal['actual']).to eq(refusal['expected'])
    expect(wire.calls).to be_empty
  end

  it 'explains when current semantic search is unavailable despite a valid operator target' do
    credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
    org.update_columns(ai_quota_credits_override: 0, ai_quota_buffer_override: 0)
    permit
    result = described_class::Overview.call { next_operation }
    row = result[:organisations].sole
    expect(row).to include(payer: :operator, semantic: false, search_blocker: :quota)
    expect(row[:reasons]).not_to include(:quota)
    expect(run_action(:plan, **target)[:offer]).to be_present
    expect(wire.calls).to be_empty
  end

  it 'retains only validated identifiers on a refused override at the console boundary' do
    permit
    approved = approve_plan
    data = identity.merge(order: approved, release: credential.access_token)
    code = described_class::Console.call(action: :start, locale: 'de', input: StringIO.new(data.to_json), output: StringIO.new)
    expect(code).to eq(64)
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value)
    expect(events.join.include?(credential.access_token)).to be(false)
    refusal = events.map { |value| JSON.parse(value) }.select { |event| event['result'] == 'invalid_arguments' }.sole
    expect(refusal).to include('actor_id' => operator.id, 'organisation_id' => org.id)
    expect(refusal.dig('expected', 'id')).to eq(approved.id)
    expect(refusal['actual']).to eq(refusal['expected'])
    expect(live.resolve.order).to eq(approved)
    expect(wire.calls).to be_empty
  end

  it 'excludes unknown inventory from the installation upper bound even at a known price' do
    credential.update_column(:embedding_cost_per_1m_cents, 2)
    permit
    create(:note, organisation: org, project:, creator: admin, content: 'unprocessed text', embeddings_creation_flag: true)
    result = described_class::Overview.call { next_operation }
    expect(result[:organisations].sole).to include(payer: :operator, records: 0, incomplete: true, upper: nil)
    expect(result[:totals][:operator]).to include(unknown_bounds: 1, known_upper: nil, incomplete: 1)
    expect(wire.calls).to be_empty
  end

  %i[unavailable_package invalid_tier].each do |blocker|
    it "reports #{blocker} for the current choice without disabling an existing search" do
      permit
      if blocker == :unavailable_package
        package.update_column(:active, false)
      else
        AiPackageTier.where(ai_package_id: package.id, key: 'fast').delete_all
      end
      next_operation
      result = described_class::Overview.call { next_operation }
      expect_refusal(blocker) { run_action(:plan, **target) }
      expect(result[:organisations].sole).to include(payer: :operator, semantic: true, search_blocker: nil)
      expect(result[:organisations].sole[:reasons]).to include(blocker)
      expect(wire.calls).to be_empty
    end
  end

  it 'requires a fresh billing bound when confirming the same account on a changed deployment' do
    proof = attest
    credential.update_column(:api_base, 'https://vectors.example.com/v2')
    current = run_action(:inspect_access, credential_id: credential.id)
    same = current.merge(account_id: proof[:account_id], same_account: true)
    expect_refusal(:unbounded) { run_action(:confirm, **same) }
    expect(live.resolve.proposal.recipient['account_id']).to be_nil
    confirmed = run_action(:confirm, **same, tokens_per_input: 2000)
    expect(confirmed[:account_id]).to eq(proof[:account_id])
    expect(live.resolve.proposal.recipient['account_id']).to eq(proof[:account_id])
    expect(wire.calls).to be_empty
  end

  it 'rejects a false billing bound even when the deployment is unchanged' do
    proof = attest
    credential.update_column(:access_token, wire.key('rotated'))
    current = run_action(:inspect_access, credential_id: credential.id)
    expect_refusal(:unbounded) { run_action(:confirm, **current, account_id: proof[:account_id], same_account: true, tokens_per_input: false) }
    expect(live.resolve.proposal.recipient['account_id']).to be_nil
    expect(wire.calls).to be_empty
  end

  it 'attributes a refused repeat approval to the original order even while another order is pending' do
    permit
    offer = run_action(:plan, **target).fetch(:offer)
    original = run_action(:approve, offer:).fetch(:order)
    completed = hand_over(transition(:start, original))
    run_action(:ceiling, limit: 1000)
    pending = approve_plan(kind: 'operator', package_id: publish('second').id)
    expect_refusal(:stale) { run_action(:approve, offer:) }
    events = SystemSetting.where("key LIKE 'embedding_operations:event:%'").pluck(:value)
    refused = events.map { |value| JSON.parse(value) }.select { |event| event['result'] == 'stale' }.sole
    expect(refused['order_id']).to eq(completed.id)
    expect(refused['actual']).to include('id' => completed.id, 'state' => 'completed')
    expect(refused.to_json).not_to include(pending.id, offer, 'price_basis')
    expect(live.resolve.order).to eq(pending)
    expect(wire.calls).to be_empty
  end
end
