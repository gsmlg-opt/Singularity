# Collection rollout

1. Add run checkpoints, content-addressed response bodies and page membership. Retain the one-shot collector contract.
2. Route network sources through bounded fetch and pure parse callbacks. Persist one page per transaction and use the existing per-site queues for continuation.
3. Expose current progress, replay and refresh controls. Add archive tables to logical backup and recovery.
4. Exercise real PostgreSQL, offline HTTP fixtures, release migrations and a backup round trip. Check the source and run pages before publishing.
