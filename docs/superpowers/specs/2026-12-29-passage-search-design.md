# Passage retrieval

Index content, README, manual instructions and summary separately. Fall back to the title for metadata-only records. Each window contains at most 900 Unicode graphemes with 80 graphemes of overlap inside a chapter or page. Verified PDF or EPUB offsets take precedence over Markdown headings. A passage pins the section digest, revision, start and length used by the read API. For a literal match, narrow the excerpt to the matching paragraph when possible. A semantic result reports the starting paragraph of its window. The first paragraph is 1. An empty line separates paragraphs.

Use one row lock per item, recheck for a concurrent index builder, and write a whole revision in a transaction. A text revision, identifier change or location edit invalidates the local passages and cascades to all embedding namespaces. Version restoration uses the archived location map for that text. If an older revision has no map, omit the page. The local worker remains independent of external model settings.

Keep the original full-text and metadata probes. Add up to eight longest-match technical dictionary variants that retain terms outside the match. Technical aliases such as 大语言模型 and LLM work in both directions. Use the existing Han character and bigram index for words outside the dictionary.

Select up to 512 semantic candidates by HNSW or signature, score the original normalized arrays and keep only the best hit for each item at cosine similarity 0.5 or higher. Fuse the top 100 semantic items with lexical ranks using reciprocal rank fusion with constant 60. Pin exact title and identifier matches. Return at most one passage per item, preferring a literal hit when available.

An explicitly configured reranker may reorder the first 30 hybrid hits after excluding pinned matches. Request the same prefix across pages and preserve the original ordering for tied scores. Partial, duplicate, malformed and unavailable responses retain the original rank. A read query never schedules indexing. Local lexical mode does not contact model services.

See the [upgrade guide](../../upgrade-0.9.md) for data disclosure, backfill and rollback.
