# frozen_string_literal: true

require 'tempfile'

module Lalabase
  module Indexer
    # Embeds a batch of extracted symbol hashes and inserts them as CodeSymbol
    # rows for one repository. Shared by the initial index (ProjectIndexerJob —
    # full per-repo replace) and the incremental re-index (RepoReindexJob —
    # per-file replace). insert_all → no per-row ActiveRecord callbacks.
    module SymbolPersistence
      # Raised when the embedding provider returns a different number of vectors
      # than symbols we asked it to embed — see the guard in .persist for why we
      # refuse to insert in that case.
      class EmbeddingCountMismatch < StandardError; end

      # Rows per statement, where no request has to carry their texts.
      SWAP_SLICE = 1000

      # What a model wrote about the whole project, once.
      PROJECT_TEXTS = [ProjectLayer4Vision, ProjectCapability].freeze

      # What the extractor says about a symbol. Two that agree in all of it are the same.
      EXTRACTED = %i[symbol_type name qualified_name file_path start_line end_line signature language metadata].freeze

      module_function

      # @param repo [ProjectRepository]
      # @param embed_provider [Lalabase::Llm::Provider] the repository owner’s configured writer
      # @param symbols [Array<Hash>] extractor output (signature, qualified_name, …)
      # @return [Integer] number of rows inserted
      def persist(repo:, embed_provider:, symbols:)
        return 0 if symbols.empty?

        embeddings = embed(repo, embed_provider, symbols)
        insert(repo, embed_provider, symbols, embeddings)
      end

      def embed(repo, embed_provider, symbols)
        embed_provider.verify_indexing_access!(repo.organisation)
        embeddings = embed_provider.embed_batch(texts: symbols.map { |s| s[:signature] })
        # One embedding per symbol is the contract. If the provider returns fewer
        # (partial response / bug), `zip` would pad rows with a nil embedding and
        # insert_all would SILENTLY persist unsearchable symbols. Fail loudly so
        # the job's rescue marks the index `failed` (and can retry) instead.
        raise EmbeddingCountMismatch, "#{symbols.size} symbols, #{embeddings.size} embeddings" if embeddings.size != symbols.size

        embeddings
      end
      private_class_method :embed

      def insert(repo, embed_provider, symbols, embeddings)
        # Provenance stamped once for the whole batch: the full triple on the sidecar
        # rows (embedding v2 PR 2). The CodeSymbol rows carry no provenance since
        # PR 7 — the sidecar row IS the vector-space statement.
        triple = Lalabase::Indexer::EmbeddingColumns.from(embed_provider)

        # Pre-generate the CodeSymbol UUIDs client-side so each sidecar row can point
        # at its symbol deterministically — no reliance on insert_all RETURNING order
        # (embedding v2 PR 2, §3.4b).
        rows = rows_for(repo, symbols)
        # Sidecar rows, one per symbol, keyed to the pre-generated UUID; source_hash
        # over the EXACT signature that was embedded (== row[:signature]). The vector
        # comes from `embeddings`, which is index-aligned with `rows` (both derive
        # from `symbols` in order, and the count guard above proved the sizes match).
        sidecar_rows = rows.each_with_index.map do |row, i|
          {
            organisation_id: row[:organisation_id],
            embeddable_type: 'CodeSymbol', embeddable_id: row[:id],
            **triple,
            embedding: embeddings[i],
            source_hash: ContentEmbedding.source_hash_for(row[:signature]),
            indexed: true, embedded_at: Time.current
          }
        end
        # insert_all: DELIBERATE bulk insert (performance with many symbols); the data
        # comes from the extractor, so model validation is intentionally bypassed here.
        # Both inserts share ONE transaction (m1): joins the caller's
        # CodeSymbol.transaction (ProjectIndexerJob / RepoReindexJob) when present, and
        # is self-sufficient for any future caller without one. Timestamps are filled by
        # insert_all automatically on both tables.
        # insert_all applies the tenant scope over the supplied organisation_id.
        # Both rows must stay with the owner even under a different ambient tenant.
        ActsAsTenant.with_tenant(repo.organisation) do
          CodeSymbol.transaction do
            CodeSymbol.insert_all(rows)
            ContentEmbedding.insert_all(sidecar_rows)
          end
        end
        rows.size
      end
      private_class_method :insert

      # Generated project texts and signatures have no source row yet.
      # Their release belongs to the repository that supplied them.
      def repository_writer(repo, provider)
        provider.for_embedding_source do |owner|
          owner.code_indexing? && owner.id == repo.organisation_id &&
            ProjectRepository.joins(:project).exists?(id: repo.id, project_id: repo.project_id, organisation_id: owner.id,
                                                      projects: { organisation_id: owner.id })
        end
      end

      # From installation, a full scan can be used as evidence even before
      # the first build. Keep the previous index and its revision until
      # every batch is back, with only one batch of vectors in memory. The
      # anonymous file holds numbers alone and closes on any exit.
      def replace_standard(index:, symbols:, provider:, base:, file_paths: nil, version: nil)
        repo = index.project_repository
        size = ProjectIndexerJob::LAYER_1_BATCH_SIZE
        provider = repository_writer(repo, provider)
        dims = provider.expected_embedding_dims
        Tempfile.create(anonymous: true) do |buffer|
          buffer.binmode
          symbols.each_slice(size) do |batch|
            embed(repo, provider, batch).each do |vector|
              raise EmbeddingCountMismatch unless vector.size == dims

              buffer.write(vector.pack('G*'))
            end
          end
          buffer.rewind
          Embeddings::Installation.store_standard(repo.organisation, provider) do |verify|
            index.lock!
            next false unless current?(index, base, version)

            verify.call
            scope = CodeSymbol.where(project_repository_id: repo.id)
            scope = scope.where(file_path: file_paths) if file_paths
            ContentEmbedding.purge_for(embeddable_type: 'CodeSymbol', embeddable_ids: scope.select(:id))
            scope.delete_all
            symbols.each_slice(size) do |batch|
              embeddings = batch.map do
                vector = buffer.read(dims * 8)&.unpack('G*')
                raise EmbeddingCountMismatch unless vector&.size == dims

                vector
              end
              insert(repo, provider, batch, embeddings)
            end
            index.update!(yield)
          end
        end
      end

      # The rows alone, in one transaction with the state of the index that vouches
      # for them. For a run beside which somebody else writes the vectors
      # (Embeddings::SourceChanges): the files were read before, nothing in here
      # leaves the process, and two runs of one repository take turns. A symbol that
      # is still the same keeps its row, and with it the vector: reading a repository
      # again asks nobody for what is there. It asks for what is still missing in all
      # of the repository, whichever files changed: an indexed one is read in
      # differences from then on, and nobody edits a symbol.
      #
      # @param file_paths [Array<String>, nil] replace these files alone, which are
      #   the difference to the commit `base`. An empty one replaces nothing.
      # @param standing [Array<Class>] the texts of the project that were there before
      #   this run. What it wrote itself is on its way already.
      # @yieldreturn [Hash] what the index vouches for from now on, asked under its lock
      # @return [Boolean] false when another run has moved the index on from `base`
      def swap(index:, symbols: [], file_paths: nil, base: index.last_indexed_commit, standing: PROJECT_TEXTS, version: nil)
        ActsAsTenant.with_tenant(index.organisation) do
          CodeSymbol.transaction do
            index.lock!
            next false unless current?(index, base, version)

            repo = index.project_repository
            stock = CodeSymbol.where(project_repository_id: repo.id)
            gone, added = difference(file_paths ? stock.where(file_path: file_paths) : stock, rows_for(repo, symbols))
            gone.each_slice(SWAP_SLICE) { |ids| CodeSymbol.where(id: ids).delete_all }
            added.each_slice(SWAP_SLICE) { |rows| CodeSymbol.insert_all(rows) }
            [stock, *standing.map { |text| text.where(project_id: repo.project_id) }].each do |rows|
              Embeddings::SourceChanges.look_again(rows, index.organisation_id)
            end
            index.update!(yield)
          end
        end
      end

      # Called under the index lock. A new full scan can start and
      # finish without changing the commit that the previous scan saw.
      def current?(index, base, version)
        index.last_indexed_commit == base && (!version || (index.index_version == version && index.status == 'indexing'))
      end

      # The ids that go and the rows that come. The same symbol can stand in a file twice.
      def difference(old, rows)
        stock = old.pluck(:id, *EXTRACTED).group_by { |_, *values| values }.transform_values { |same| same.map(&:first) }
        added = rows.reject { |row| stock[row.values_at(*EXTRACTED).map(&:as_json)]&.shift }
        [stock.values.flatten, added]
      end

      def rows_for(repo, symbols)
        symbols.map do |sym|
          {
            id: SecureRandom.uuid,
            organisation_id: repo.organisation_id,
            project_repository_id: repo.id,
            **EXTRACTED.index_with { |attribute| sym[attribute] },
            metadata: sym[:metadata] || {}
          }
        end
      end
    end
  end
end
