# Storage, jobs and recovery

System → System status summarizes queue state, knowledge counts, database and index storage. Offer manual retry only for reviewed, uniquely keyed workers in retryable or discarded state. Lock the row and re-check eligibility. Promote delayed retries in place. Requeue exhausted jobs through Styx uniqueness and mark their original row to prevent replay. Show neither arguments nor errors in the UI.

An on-demand, asynchronous integrity scan streams original files and covers. Report missing files and digest mismatches. Old covers without a saved SHA-256 get a signature check. Never follow symlinks, accept arbitrary paths, or erase originals. Only quarantine a recognized orphan after a day, checking age and references again under a write-excluding database lock. Leave temporary files and unknown names alone.

The offline backup command can verify a snapshot without importing data. Only aggregate counts, operation, outcome and time are retained locally. Successful restoration to a separate instance is the recovery drill and appears on that instance. The operational history, managed credentials, model profiles and API access events are excluded from snapshots.

## Operator procedure

1. With writers stopped, run `bin/backup create /backups/snapshot-01` on the source instance. Use a fresh absolute path outside the data directory. Protect this directory as private user data.
2. Run `bin/backup verify /backups/snapshot-01` with the **source** database configured. Verification compares the schema, JSONL counts and checksums, original digests and asset manifest. A successful checksum comparison does not authenticate an untrusted snapshot. Both commands record their outcome in the local database.
3. For a recovery drill, use the same release on an isolated instance, migrate a fresh database and select an empty, dedicated data directory. Run `bin/backup restore /backups/snapshot-01` there. The restore itself verifies checksums. Running a separate verify on that target first would create an operation record and invalidate the empty-target requirement.
4. Start the isolated instance. In System status check the successful restore record, counts and manual file scan. Inspect representative sources and annotations before relying on the snapshot. Reconfigure credentials and model endpoints separately.

The file scan reports up to 100 issues at a time. After reviewing each eligible orphan, the operator can move it to `quarantine/<random-id>/<original-name>` under the same data directory. This directory is outside the snapshot. Retain it separately until reviewed. To recover a file, stop writers, confirm the digest and expected location, and return it manually to its original directory only if the destination is absent.
