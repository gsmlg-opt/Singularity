# English Wikipedia snapshots

The sole dataset is Wikimedia Enterprise Structured Contents enwiki_namespace_0.
A singleton opt-in source shares Sources, FetchRun, Styx and DataDir. A bulk
collector contract is necessary because normal page archives cap response size
at 16 MiB and take the first duplicate. A snapshot needs resumable transfers,
a streaming parser, batch writes and highest-revision selection across the whole
inventory. Neither the ordinary item history nor embeddings should fan out to
millions of articles. Keep the raw bundle on disk and independent queryable
projections in PostgreSQL with article provenance and full structured data.

Compare upstream versions each calendar month after the second at 02:00 in
Shanghai, retry missed schedules, and allow explicit collection. Never transmit
credentials to redirected hosts. Check the transfer identity before appending.
Reject partial, malformed and mismatched inventories before publication.
Readers continue using the active generation during imports. Keep one previous
generation for rollback. Preserve existing knowledge data and its backup path.
