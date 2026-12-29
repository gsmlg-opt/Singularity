# Offline backup and recovery

Back up one PostgreSQL database and its matching `DATA_DIR` together. Use a
private, encrypted storage volume for snapshots. The files themselves are
unencrypted. They contain the user's documents, repository names, URLs, source
history, edits and previous versions. Never treat them as public exports.

## Create

1. Stop all web, collector and background worker processes that share this
   database or file store. Keep PostgreSQL running.
2. Run the release with its normal environment including `DATABASE_URL`,
   `SECRET_KEY_BASE` and `DATA_DIR`. Give the release user read access to the
   data volume and write access to a separate existing backup parent directory.
3. Run `bin/backup create /backups/singularity-2026-12-29` with a new directory
   name. For Docker use the same release image with this command in place of
   `bin/server` and mount both volumes. No web endpoint or scheduler starts.
4. Check the command exit status and row/file counts. An incomplete snapshot
   must not be used. Periodically test restoration to a separate instance.

## Restore

1. Use the same release and a trusted snapshot. Point `DATABASE_URL` at a
   different, newly created empty database. The role needs migration privileges,
   including permission to install the PostgreSQL `pg_trgm` extension, and to
   reset sequences. Set `DATA_DIR` to a new empty volume or a nonexistent
   subdirectory of a writable parent. Keep all application processes stopped.
2. Run `bin/backup restore /backups/singularity-2026-12-29`. Never run
   `bin/server` or the normal seed task on the new database first. The restore
   command applies migrations to a fresh schema without seeding. It also accepts
   an empty, already migrated schema with exactly matching migration versions.
   Existing rows, queued jobs and nonempty data directories prevent restore.
3. Check the row and file counts. Set deployment credentials separately, start
   the new instance and verify sample downloads, history, search and links.
   Retry any interrupted extractions from the UI. Keep the original instance
   intact until the checks have succeeded.
4. On failure PostgreSQL rolls back imported rows and sequence resets. Schema
   migrations applied to a brand new database may remain. The tool cleans up
   directories it created during ordinary failures. A power loss can leave
   partial data files. Use a new empty target for another attempt.

## Format and boundaries

The writer holds PostgreSQL SHARE locks for a consistent snapshot. It writes
one JSONL file per allowlisted application table in ID order and streams
referenced documents, EPUB/PDF originals and JPEG/PNG covers. The manifest
records migration versions, table checksums, row counts and an aggregate
checksum over ordered asset names and their individual hashes. Restore derives
paths from validated digests and formats, refuses symlinks at the snapshot and
asset boundaries, checks original bytes against their content IDs and verifies
all checksums before committing. The manifest detects corruption. It cannot
authenticate an untrusted backup.

Settings include only theme and default-source seed history. GitHub tokens,
other settings, runtime configuration, job arguments and raw operational
errors are excluded. Unknown source configuration fields and obvious
credential-bearing URLs stop export. User content may still include sensitive
material. PostgreSQL rebuilds generated search data, the configured embedding
worker can re-index items, and a later RFC sync rebuilds its local mirror.
Links, revisions, manual provenance and run histories survive the restore.
Running fetches and pending extractions are marked failed to enable retry.
