# English Wikipedia implementation

1. Verify the fixed Enterprise API endpoints, token lifecycle and resume contract. Cover partial transfers, rotation, redirects and failure paths offline.
2. Stream and validate the archive and NDJSON. Test nested sections, malformed and duplicate records, truncation and bounded memory.
3. Stage articles in batches. Verify counts, revision choice, atomic activation, reuse and rollback with PostgreSQL.
4. Integrate a singleton scheduled source and LiveView reader with searchable title and text, references and revision links.
5. Test the release, upgrade, recovery, and document credentials, disk requirements and operator controls.
