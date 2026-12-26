# frozen_string_literal: true

require_relative 'operations_support'

RSpec.describe Embeddings::Lifecycle, 'deployment', :ci_guard, :chat_wire, :real_transactions do
  include_context 'verified operations'

  let(:gate) { described_class::Release }
  let(:version) { 'a' * 40 }

  def tagged(tag = version, &)
    named("lalabase:#{tag}", &)
  end

  def named(name)
    previous = db.select_value('SHOW application_name')
    db.execute("SET application_name = #{db.quote(name)}")
    yield
  ensure
    db.execute("SET application_name = #{db.quote(previous)}")
  end

  # Another client of the database, connected under `name` while the block runs.
  def beside(name)
    ready = Queue.new
    finish = Queue.new
    thread, pid = in_thread(:client) do
      named(name) do
        ready << true
        Timeout.timeout(10) { finish.pop }
      end
    end
    Timeout.timeout(10) { ready.pop }
    yield
  ensure
    stop([thread], [pid], finish) if thread
    # The connection of the run goes back to its pool, unmarked again. Its
    # backend leaves pg_stat_activity a moment after the socket closed.
    ApplicationRecord.connection_handler.flush_idle_connections!
    wait_until_gone(pid) if pid
  end

  # Never raises: an ensure must not replace the failure of the example, and
  # the next client checks first that nothing else holds the gate shut.
  def wait_until_gone(pid, within: 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    ApplicationRecord.uncached do
      loop do
        db.execute('SELECT pg_stat_clear_snapshot()')
        break unless db.select_value("SELECT 1 FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

        sleep 0.05
      end
    end
  end

  before do |example|
    # Earlier examples can leave an unmarked Solid Queue connection in
    # its own pool. Start this deployment with only its own clients.
    handler = ApplicationRecord.connection_handler
    handler.clear_active_connections!
    handler.flush_idle_connections!
    allow(gate).to receive(:installed?).and_return(true) unless example.metadata[:restart]
    allow(Lalabase::Deployment).to receive(:embedding_version).and_return(version) unless example.metadata[:boot]
  end

  it 'requires a boot-pinned release and two matching acknowledgements', :boot do
    deployment = Lalabase::Deployment.dup
    deployment.remove_instance_variable(:@embedding_version) if deployment.instance_variable_defined?(:@embedding_version)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_RELEASE').and_return(version)
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_WRITERS').and_return(nil)
    file = instance_double(Pathname, file?: true, read: version)
    unconfirmed = deployment.dup
    allow(unconfirmed).to receive(:revision_file).and_return(file)
    expect(unconfirmed.embedding_version).to be_nil
    allow(deployment).to receive(:revision_file).and_return(file)
    allow(ENV).to receive(:[]).with('LALABASE_EMBEDDING_WRITERS').and_return("session:#{version}")
    expect(deployment.embedding_version).to eq(version)
    allow(file).to receive(:read).and_return('b' * 40)
    expect(deployment.embedding_version).to eq(version)
    next_boot = deployment.dup
    next_boot.remove_instance_variable(:@embedding_version)
    allow(next_boot).to receive(:revision_file).and_return(file)
    expect(next_boot.embedding_version).to be_nil
  end

  it 'blocks an unmarked connection, a demo reset, missing writers and a different worker version' do
    expect(gate.call).to be(false)
    tagged do
      expect(gate.call).to be(true)
      allow(Lalabase::Demo).to receive(:enabled?).and_return(true)
      expect(gate.call).to be(false)
      allow(Lalabase::Demo).to receive(:enabled?).and_return(false)
      allow(gate).to receive(:secured?).and_return(false)
      expect(gate.call).to be(false)
      allow(gate).to receive(:secured?).and_call_original
      ready = Queue.new
      finish = Queue.new
      thread, pid = in_thread(:old) do
        tagged('b' * 40) do
          ready << true
          Timeout.timeout(10) { finish.pop }
        end
      end
      Timeout.timeout(10) { ready.pop }
      expect(gate.call).to be(false)
    ensure
      stop([thread], [pid], finish) if thread
    end
  end

  # The nightly backup reads the whole database for minutes. It must not close
  # the gate meanwhile: that pauses a build until somebody resumes it.
  it 'lets a pg_dump read beside the release and still blocks every other client' do
    tagged do
      expect(gate.call).to be(true)
      # One look at the sessions per client: the repetition is the table.
      Prosopite.pause do
        { 'pg_dump' => true, 'pg_dumpall' => false, 'pg_restore' => false, 'psql' => false, '' => false,
          "lalabase:#{'b' * 40}" => false }.each do |name, open|
          expect(gate.call).to be(true), "nothing else connected before #{name.inspect}"
          beside(name) { expect(gate.call).to be(open), "#{name.inspect} beside the release" }
        end
      end
    end
  end

  it 'requires the blob relation hooks even with a uniform deployment' do
    tagged do
      expect(gate.call).to be(true)
      allow(gate).to receive(:protected_relations?).and_call_original
      allow(gate).to receive(:protected_relations?).with(ActiveStorage::Blob, EmbeddingSourceBlob::Writes).and_return(false)
      expect(gate.call).to be(false)
    end
  end

  it 'blocks a previously provisioned demo and recognises an installed index after a restart without configuration', :restart do
    gate.remember!
    rebooted = gate.dup
    rebooted.remove_instance_variable(:@installed) if rebooted.instance_variable_defined?(:@installed)
    tagged do
      expect(rebooted.call).to be(true)
      allow(Lalabase::Demo).to receive(:marked?).and_return(true)
      expect(rebooted.call).to be(false)
    end
    rebooted.remove_instance_variable(:@installed)
    allow(Lalabase::Deployment).to receive(:embedding_version).and_return(nil)
    expect(rebooted.installed?).to be(true)
    expect(rebooted.call).to be(false)
  end

  it 'passes the default release through approval, delivery, activation and the ordinary job' do
    tagged do
      credential.update_columns(embedding_cost_per_1m_cents: 2, included_in_quota: true)
      permit
      create(:project_capability, project:, description: 'original')
      plan = operations.call(action: :plan, **identity, **target)
      expect(plan.fetch(:released)).to be(true)
      approved = operations.call(action: :approve, **identity, offer: plan.fetch(:offer)).fetch(:order)
      expect(SystemSetting.exists?(key: gate::MARKER)).to be(true)
      operations.call(action: :start, **identity, order: approved)
      take(described_class::OperationsJob).each { |entry| ActiveJob::Base.execute(entry) }
      order = live.resolve.order
      ready = operations.call(action: :ready, **identity, order:).fetch(:order)
      operations.call(action: :complete, **identity, order: ready)
      create(:project_capability, project:, description: 'subsequent')
      take(described_class::OperationsJob).each { |entry| ActiveJob::Base.execute(entry) }
      expect(stored(order.target_generation_id, type: 'ProjectCapability').size).to eq(2)
      expect(wire.calls.pluck(3)).to eq(%w[first first])
    end
  end

  it 'settles a reserved answer if a different client version appears during HTTP' do
    tagged do
      first_activation
      create(:project_capability, project:, description: 'one')
      started = transition(:start, customer_order)
      wire.on_request = lambda do |_|
        db.execute("SET application_name = 'old'")
        nil
      end
      described_class::OperationsJob.new.perform(messages_for_job.last)
      expect(gate.call).to be(false)
      expect(live.resolve.order).to have_attributes(state: 'paused', inflight_batch: nil)
      expect(org.ai_usages.pluck(:tokens_used)).to eq([3])
      expect(stored(started.target_generation_id, type: 'ProjectCapability')).to be_empty
      expect(wire.calls.size).to eq(1)
    end
  end

  it 'withdraws rich text changed without callbacks under the same barrier' do
    first = first_activation
    input = note_text('withdrawn', create_embeddings: true)
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    expect(filed(first.target_generation_id)).not_to be_empty
    ActionText::RichText.where(record: input.fragmentable).update_all(body: 'replaced')
    expect(filed(first.target_generation_id)).to be_empty
  end

  it 'checks for a late mixed deployment after the inventory and before handover' do
    tagged do
      permit
      approved = start_build
      ready = transition(:ready, approved)
      allow_any_instance_of(described_class::Completeness).to receive(:verify!).and_wrap_original do |verify, *args, **keys|
        verify.call(*args, **keys).tap { db.execute("SET LOCAL application_name = 'old'") }
      end
      expect_refusal(:closed) { operations.call(action: :complete, **identity, order: ready) }
      expect(live.resolve.activation_id).to be_nil
      expect(live.resolve.order).to eq(ready)
    end
  end

  it 'supports bulk writes with disabled returning and withdraws a replaced file' do
    first = first_activation
    input = note_text('withdrawn', create_embeddings: true)
    described_class::Writer.call(organisation_id: org.id, authority: verified, type: 'Fragment', ids: [input.id])
    blob = ActiveStorage::Blob.create_and_upload!(io: StringIO.new('synthetic'), filename: 'example.txt')
    attributes = { record_type: 'Note', record_id: input.fragmentable_id, blob_id: blob.id, name: 'files', created_at: Time.current }
    expect(filed(first.target_generation_id)).not_to be_empty
    result = ActiveStorage::Attachment.insert_all!([attributes], returning: false)
    expect(result.rows).to be_empty
    expect(filed(first.target_generation_id)).to be_empty
  end
end
