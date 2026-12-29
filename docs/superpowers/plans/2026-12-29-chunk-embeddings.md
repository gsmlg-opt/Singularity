# Passage embedding rollout

1. Gate indexing, activation and query requests on an explicit operator flag. Keep connection probes available.
2. Prepare missing passages before each batch. Cache validated vectors per chunk in a distinct namespace and reject stale responses.
3. Separate items awaiting chunking from passage progress in System → Embeddings.
4. Exercise upgrade behavior, late edits, long documents, batch continuation, oversized input and profile changes with local HTTP fixtures.
