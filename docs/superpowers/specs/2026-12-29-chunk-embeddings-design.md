# Passage embeddings

## Data boundary

Passage vectors cover the full text of each indexed section. A v0.8 provider
previously received a short excerpt per item. After upgrading, explicitly set
`EMBEDDING_PASSAGES=true` on the server to authorize the broader disclosure.
This applies to both saved profiles and the environment default. Review the
selected endpoint, estimated request volume, retention and model cost first.
Without that flag, vector lookup, indexing and model activation are disabled,
and a saved selection can be paused. The connection test still uses a fixed sample.
An optional external reranker is configured independently.

An enabled provider receives one input per passage with title, external ID,
author, ISBN, summary and section metadata. Queries are sent only when a usable
vector exists for that exact endpoint, model and width. No source text or
credential enters the job arguments. A running request may finish after pause.

## Worker and progress

One execution prepares up to 24 items and makes at most one request for up to
16 passages, further limited by vector width. Complete passage bodies are
preserved. A body exceeding 64 KiB through unusually large Unicode combining
sequences stays in the retry count without leaving the host. Editing the source
to shorten the sequence regenerates the passages. Failed requests are retried
individually after a five-minute delay, behind unprocessed passages.

Indexed, pending and retry counts measure passages for the active namespace.
Items awaiting chunking are counted separately because their eventual passage
count is unknown. The `chunk-v1:` namespace isolates vectors from older
excerpt-based input. The worker rechecks the current revision, chunk ID and
input before publishing a response. Updating an item invalidates the old
passages and all associated vectors, including inactive models.
