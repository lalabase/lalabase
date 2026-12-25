# frozen_string_literal: true

# Semantic search over the vectors of the access an organisation uses today.
# Entry point: embed, nearest, vectors, covers?
module Embeddings
  # The default reader delegates generation queries to their issuer.
  # A failed check never falls back to another index or provider.
  module StandardIndex
    module_function

    def embed(text, organisation, **)
      reader = Installation.search(organisation)
      return reader.embed(text, organisation) if reader

      Lalabase::QueryEmbedding.embed(text, organisation, **)
    end

    def nearest(**options)
      reader = Installation.issued(options[:query_vector])
      return reader.nearest(**options) if reader

      NearestNeighbors.call(**options)
    end

    # Vectors of records already found, by id. A record without a row in the
    # current space is left out. The space is the one the query came from: a
    # similarity between two spaces would be a number without a meaning.
    def vectors(embeddable_type:, organisation:, ids:, query_vector:)
      reader = Installation.issued(query_vector)
      return reader.vectors(embeddable_type:, organisation:, ids:, query_vector:) if reader

      space = Lalabase::Llm::Factory.search_space_for(organisation, vector: query_vector)
      ContentEmbedding.where(embeddable_type:, embeddable_id: ids, organisation_id: organisation.id, indexed: true, **space)
                      .pluck(:embeddable_id, :embedding).to_h
    end

    # Says nothing about gaps: the index health answers for those.
    def covers?(**options)
      reader = Installation.issued(options[:query_vector])
      return reader.covers?(**options) if reader

      Installation.legacy_reader?(options[:organisation]&.id)
    end
  end
end
