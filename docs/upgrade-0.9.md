# Upgrade to Singularity v0.9.0

## Before migrating

1. Stop writers. Back up PostgreSQL and the entire data volume together. Keep the old image and current runtime configuration. A logical snapshot is specific to the schema that wrote it. Restore that snapshot with the matching release first.
2. Allow temporary free disk space for the passage text, lexical indexes and one vector per passage per enabled model. Large libraries may take time to finish backfilling. The migration replaces the derived whole-item vector cache. Originals, annotations, links, model profiles and item revisions remain.
3. Review each provider's access to full text. The previous version sent a short excerpt per item. **Passage embedding sends all indexed sections over successive requests** including private instructions and README text. Even an existing active provider needs explicit authorization with `EMBEDDING_PASSAGES=true`. Leave it unset to keep embeddings paused. Reranking is configured independently and can send queries and snippets even when embedding is paused. Leave `RERANKER_URL` unset for local-only use.
4. Run `bin/migrate` before starting the release. The container runs this automatically. Do not run writers from different versions together.

## After starting

- Local passage indexes fill automatically from existing text. Item search is available while the index fills. Check System status for failed jobs. A missing passage can mean indexing is incomplete or that only metadata matched.
- Run `bin/singularity rpc 'Singularity.Knowledge.backfill_book_content()'` and `bin/singularity rpc 'Singularity.Knowledge.backfill_pdf_locations()'` against the running node, with release distribution enabled. These enqueue extraction from originals for older books and previously imported PDF documents. Verify several EPUB chapter labels and PDF pages. Unverified pages are intentionally omitted. Scanned images still require an external OCR step.
- For an OpenAI-compatible endpoint such as a Backplane proxy, set the full `EMBEDDING_URL` ending in `/v1/embeddings`, its `EMBEDDING_MODEL`, actual output width in `EMBEDDING_DIMENSIONS` and optionally `EMBEDDING_API_KEY`. Alternatively, configure approved [provider aliases and profiles](superpowers/specs/2026-12-29-embedding-profiles-design.md). Test a model with the fixed sample before authorizing full text. Check System → Embeddings for unprocessed items, indexed passages and retries. Switching models keeps other indexes available for later reuse.
- PostgreSQL 17 with pg_trgm works without pgvector. If the server already has the pgvector package, run `bin/vector-index 768` as a database role with permission to enable the extension and build the index, substituting the real width. Repeat for other widths and after a logical restore. The build is concurrent. See [HNSW limits and tuning](superpowers/specs/2026-12-29-vector-index-design.md).
- Optionally set `KNOWLEDGE_DICTIONARY` to a JSON object such as `{"消息队列":["MQ","message queue"]}`. Entries override built-in aliases with the same key. Restart the release. Query-time changes do not require reindexing.
- Optionally set `RERANKER_URL`, `RERANKER_MODEL` and `RERANKER_API_KEY` for a trusted rerank endpoint accepting `model`, `query`, `documents` and `top_n` and returning `results` with an integer `index` and numeric `relevance_score` for every input. Use an authenticated HTTPS endpoint outside a trusted local transport. The lexical API mode makes no model calls.

## Acceptance and recovery

Search for a term near the end of a long document. Open its passage. Send the returned `passage.citation` unchanged to MCP `knowledge_read`. Compare the excerpt and revision before and after editing the source. Also verify lexical mode with model services unavailable. The HNSW shortlist is approximate, so evaluate recall on representative data before relying on a new index.

To roll back, stop the release and restore the matching pre-upgrade database and data volume together. Restore the old configuration before restarting the earlier image. Do not point the old application at the passage schema. A schema-only rollback also discards the new passage cache and historical page metadata and requires a new embedding backfill.
