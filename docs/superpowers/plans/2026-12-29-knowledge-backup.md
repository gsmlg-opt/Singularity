# Backup implementation and acceptance

1. Use an offline release command with PostgreSQL cursors and a fixed application-table allowlist.
2. Capture only referenced originals and covers. Verify content IDs, private paths and the manifest.
3. Restore into a new target in foreign key order. Reset sequences transactionally and make interrupted work retryable.
4. Verify source history, revisions, links, binary round trips, credential exclusions, checksum failures, symlink handling, migration mismatch and overwrite refusal. Rehearse a restore to a fresh PostgreSQL database before deployment.
