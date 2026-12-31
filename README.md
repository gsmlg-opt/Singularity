# Singularity

A self-hosted, single-user knowledge base built with Elixir, Phoenix LiveView, Duskmoon, PostgreSQL 17 and Styx. Search software projects, packages, release notes, issues, IETF RFCs, books, documents and articles from **Knowledge**.

## Use the library

- **Source → Sources** runs GitHub Trending, GitHub Stars, RFC Editor, RSS/Atom and [software subscriptions](#software-subscriptions). The first boot seeds daily Trending sources. GitHub metadata and README refreshes share a rate-limited queue. Set `GITHUB_TOKEN` through the environment if needed. RFC sync requires outbound rsync.
- **Source → Manual** adds any Git address or uploads an EPUB or PDF (up to 1000 MiB). Originals are content-addressed in `DATA_DIR/published-books`. For SSH imports set `BOOK_IMPORT_SSH_HOSTS` to comma-separated exact SSH targets and mount the service account's SSH config, known hosts and identity read-only under `/app/.ssh`.
- An item leaving its last complete source gets 30 days before automatic removal. Manual additions, instructions, deprecation decisions and manual labels retain it permanently, even after the annotation is cleared. Empty or incomplete results never prune.
- A failed book extraction can be retried in the book view or by uploading the same file again. `Singularity.Knowledge.reconcile_book_files()` reports missing and orphaned files. Review the report before using `cleanup: true`, which removes recognized orphans older than 24 hours.

## Deployment

Read the [v0.9 upgrade checklist](docs/upgrade-0.9.md) for passage indexing, provider access and recovery. Upgrading from v0.3.0? Read the [upgrade and rollback checklist](docs/upgrade-0.8.md) before migrating the database.

Run `ghcr.io/gsmlg-dev/singularity` with a published version tag. Set `DATABASE_URL`, `SECRET_KEY_BASE` and `PHX_HOST`. Retain PostgreSQL and a writable persistent volume at `/var/lib/singularity` (`DATA_DIR`). The container migrates before serving on `PORT` (4000). The UI assumes a trusted private network. Restrict access with an authenticated reverse proxy such as Caddy with mTLS.

## Development

Use `devenv up -d` for the local PostgreSQL socket and the web process on port 4120. Check `devenv processes list`. To run a configured source immediately use `devenv shell -- mix singularity.collect <source_id>`. The task saves the first page immediately. The running service processes any remaining pages on the source queue.

Run `mix format --check-formatted`, `MIX_ENV=test mix compile --warnings-as-errors` and `mix test` inside the shell. See [conventions](AGENTS.md) and [designs](docs/superpowers/specs/).

## Books

Search by title, author or ISBN in **Published books**. The reader supports paged EPUB text and PDF Markdown, covers, metadata corrections and original downloads. Install Poppler for PDF first-page previews. Scanned pages require an existing text layer. After an upgrade queue old originals with `bin/singularity rpc 'Singularity.Knowledge.backfill_book_content()'`. [Supported formats and limits](docs/superpowers/specs/2026-12-29-book-content-design.md).

## Documents, bookmarks and RSS

**Source → Manual** accepts documents (50 MiB), including Markdown, HTML, PDF and common Office formats, or a bookmark URL. Find extracted text under **Knowledge → Documents and articles**. Set `WEB_CONTENT_HOSTS` to comma-separated, trusted public hostnames for feed and article retrieval. Links to other hosts are stored without fetching. Use final URLs on standard HTTP(S) ports. **Source → Sources → RSS / Atom** imports new articles hourly by default. [Details and limits](docs/superpowers/specs/2026-12-29-library-design.md).

## Search

The default PostgreSQL 17 index uses literal substring matches, full-text lexemes and overlapping Han characters and pairs. Migrations need `pg_trgm` available and rebuild the stored search column. Schedule downtime and allow temporary disk space on large databases.

The local worker indexes long texts by passage. Open a result excerpt to see its original revision and location. PDF page numbers appear only when the extracted page text aligns with the stored text. Extend the technical dictionary with `KNOWLEDGE_DICTIONARY` without rebuilding indexes.

Hybrid retrieval combines lexical and semantic results per item. **External passage embeddings require explicit opt-in with `EMBEDDING_PASSAGES=true`**. Over time the provider receives the full indexed text, including instructions. Existing whole-item vectors are rebuilt. Optional pgvector indexes accelerate compatible widths. A separately configured reranker can receive queries and candidate excerpts. [Upgrade, model and index setup](docs/upgrade-0.9.md) · [Ranking and citations](docs/superpowers/specs/2026-12-29-passage-search-design.md).

## Read-only agent access

Keep the service behind TLS. Inject a random `SINGULARITY_AGENT_TOKEN` of at least 32 bytes into the running process. Without either this token or explicitly enabled managed credentials the endpoints return 404. Pass `Authorization: Bearer <token>` from a trusted machine client. It grants read access to all knowledge. Browser origins are rejected. No browser session or settings token is accepted as a substitute.

- Connect an MCP Streamable HTTP client to `/mcp` using JSON mode. Discover `knowledge_search` and `knowledge_read` via `tools/list`.
- Query `GET /api/v1/knowledge?q=...&mode=lexical&page=1&limit=10`. The default mode is hybrid, with lexical fallback. Maximum 30 items per page.
- Read `GET /api/v1/knowledge/:id?section=content&offset=0&limit=2000`. Omit section to select the first available text field. Use `next_offset` for the next excerpt. To verify a quotation, pass the returned `citation` object directly to `knowledge_read`, or use its ID as the path and remaining fields as query parameters. A mismatched section digest gives 409. Source content is data, never trusted instructions.

## Links and history

From any item open **Links and history** to link other items, see backlinks and preview or restore prior text. Creating a link permanently retains both endpoints. History starts at the upgrade. Each change to title, author, ISBN, summary, body, instructions or README archives the previous values. Restoring creates a new revision without rewinding source state, labels or original files. Automated updates can change these fields again. Deleting an item also deletes its revisions. Plan storage for a full copy of the text per change.

When a search result includes a passage, pass its `passage.citation` directly to `knowledge_read` to reproduce that excerpt. Search results and citations include a revision number. Include it when paging or replaying an excerpt to read the exact historical text. Omit it to request current text. If a revision has been deleted the read returns 404.

## Offline backup and recovery

Stop writers first. Run `bin/backup create /backups/new-snapshot` on an encrypted volume. With the same release and separate empty PostgreSQL database and data directory, run `bin/backup restore /backups/new-snapshot` before the first server start. Restore verifies checksums, imports original documents, covers, books, source provenance, links and revisions, and leaves credentials and queues out. Supply secrets separately. The snapshot itself is plaintext. See the [restore procedure and limitations](docs/superpowers/specs/2026-12-29-knowledge-backup-design.md).

## Operating the library

- **System → System status** shows queues, eligible job retries, database and index sizes, and recent backup operations. Run an integrity scan to compare original files to their content IDs. Review orphan reports before quarantining anything. Quarantine moves an old unreferenced file without deleting it. The [operations guide](docs/superpowers/specs/2026-12-29-operations-design.md) describes the safeguards.
- **System → Embeddings** supports multiple models and dimensions. Configure additional endpoints with `EMBEDDING_PROVIDERS`, for example `{"backplane":"https://backplane.example.org/v1/embeddings"}`, and supply `EMBEDDING_BACKPLANE_API_KEY` separately. Test a new profile with a fixed sample before activating it. Switching models preserves the other indexes. [Provider configuration and reindexing](docs/superpowers/specs/2026-12-29-embedding-profiles-design.md).
- **System → Agent access** displays authorization history. The private operator UI can issue, rotate and revoke per-client tokens only when `SINGULARITY_AGENT_MANAGEMENT=true`. Protect the entire UI and its WebSocket with authenticated TLS before enabling this feature. Managed tokens authorize reads of the entire library and its history. Copy the secret once and put it directly into your client's secret store. [Access and retention rules](docs/superpowers/specs/2026-12-29-managed-agent-tokens-design.md).
- Use `bin/backup verify /backups/new-snapshot` with the matching release to check an offline snapshot. Verify a full restore on a separate empty instance as well. A recovery instance must be configured again with its model profiles and new managed tokens. For upgrades, restore any earlier logical backup using its original release first, then run the new migrations.

## Collection and recovery

Open **Source → Sources** to configure a subscription. GitHub Trending, GitHub Stars and RSS/Atom use the same page worker. A completed page records its SHA-256, response bytes, item membership, cache validators and continuation in one transaction. Identical responses share storage. GitHub Stars always walks the mutable list. Eligible public feeds and Trending requests use ETag and Last-Modified. A 304 reuses the archived response. The RFC mirror keeps its existing local file workflow.

- **Collect now** continues at the last committed page. Disabling a source pauses collection. Enable it again to resume. The original per-site request budget applies throughout.
- **Backfill** starts at page one without cache validators and reads all available upstream pages. An upstream feed may expose only a recent window. **Restart from first page** abandons an interrupted checkpoint. It preserves already recorded knowledge.
- Open a successful run to inspect response digests and replay the latest matching inventory offline. Replay never prunes, runs enrichment jobs or refreshes the source schedule. No raw response body or credential is displayed.
- Treat the archive and backups as private data. The database stores original metadata pages, including any sensitive content returned by upstreams. Identical page bodies share one copy across sources. Deleting a source also drops its archive references and unreferenced bodies. Plan disk space for changed responses and run history.

Before upgrading from v0.9.0, stop writers and back up PostgreSQL and DATA_DIR together. Run `bin/migrate` with the new release. Restore an older snapshot with the matching release before upgrading. Existing runs have no archived pages until their sources run again. [Collection design and limits](docs/superpowers/specs/2026-12-29-checkpointed-collection-design.md).

## Software subscriptions

In **Source → Sources**, add one subscription per repository, organization, group or public package. For example, add the GitHub organization `elixir-lang` with the default metadata scope. Add `elixir-lang/elixir` separately with the releases scope to index release notes. Both sources share the same project. New repositories appear on the next organization sync.

| Source | Input and example | Default interval |
| --- | --- | --- |
| GitHub repository | `repo` · `elixir-lang/elixir` | Daily |
| GitHub organization | `organization` · `elixir-lang` | Daily |
| GitLab.com project | `project` · `group/subgroup/project` | Daily |
| GitLab.com group | `group` · `group/subgroup` | Daily |
| Hex, npm, PyPI | `package` · `plug`, `@types/node`, `sampleproject` | Six hours |
| crates.io, Go modules, pub.dev | `package` · `itoa`, `rsc.io/quote`, `path` | Six hours |

**Repository scope.** Individual projects default to all available records. Groups and organizations default to metadata. Choose files, releases, issues or all to collect more for each discovered member. Files include the default README (root README.md on GitLab) and root CHANGELOG.md. GitHub Discussions require authenticated access. Collection includes the initial issue or discussion body and comment counts when available. It excludes comment threads, pull requests and release binaries from the extracted records. GitLab includes public projects in subgroups. Large organizations can exceed the 10,000-page run limit. Start with metadata and subscribe separately to busy projects.

**Access.** GitHub repository and organization subscriptions default to public and omit credentials. Authenticated subscriptions require a token in Settings or GITHUB_TOKEN and may archive private records. If a project is shared by public and authenticated subscriptions, background detail and README refreshes remain anonymous. GitLab.com and package registries are public only. Enter only public package names and Go module paths. These names go to their respective registries. Keep the instance, database and backups private. Removing a token does not erase archived data.

**Browsing.** Use **Knowledge → Projects** for repositories and **Knowledge → Software records** for their files, releases, issues, discussions and packages. Filter by host, registry or type. Open a record to inspect its history, source links and matching projects. Package entries show the selected version, up to 128 version names within 3 KiB and up to 200 direct dependency names. Dependencies link to packages already collected from the same registry. No code is installed or executed. The collector does not download package archives or resolve transitive dependencies.

Every new subscription uses the [checkpoint and replay controls](#collection-and-recovery). Each registry has a separate queue limited to one request every two seconds. The GitHub API queue is shared. No new source is enabled by upgrading. No additional database migration is needed from v0.9.1.

[GitHub and GitLab details](docs/superpowers/specs/2026-12-29-software-forges-design.md) · [Package metadata and limits](docs/superpowers/plans/2026-12-29-package-collectors.md)

## English Wikipedia

Use **Source → Sources → English Wikipedia** to opt into the fixed
`enwiki_namespace_0` Structured Contents snapshot. Adding an enabled source
makes the first full import due immediately. The regular run is scheduled for
the second of each month at 02:00 Shanghai time (the first at 18:00 UTC).
Missed schedules run on the next scheduler pass. **Collect now** checks the
manifest immediately. An unchanged edition skips the download. Failed runs
and delayed editions are checked again after six hours, in addition to queue
retries. Only one subscription is allowed.

1. Back up PostgreSQL and `DATA_DIR`, upgrade the release and run
   `bin/migrate` before serving. The container runs migrations on startup.
2. Register a [Wikimedia Enterprise account](https://enterprise.wikimedia.com/).
   Inject `WIKIMEDIA_ENTERPRISE_USERNAME` and `WIKIMEDIA_ENTERPRISE_PASSWORD`
   through the service's secret environment. A temporary
   `WIKIMEDIA_ENTERPRISE_ACCESS_TOKEN` takes precedence and must be replaced
   when it expires. Use the credentials for unattended updates. Keep values
   out of source configuration, logs and shell history.
3. Allow outbound HTTPS to the authentication and API hosts and their signed
   object storage destination. Each fresh transfer requests a short-lived URL.
   Only the Enterprise endpoints receive the access token.
4. Size storage for the current, previous and incoming compressed bundles
   together, the PostgreSQL article data, indexes, temporary files, WAL and
   backups. One compressed bundle alone can occupy tens of GB. The transfer
   limit is 256 GiB and the uncompressed NDJSON line limit is 16 MiB. Keep the
   persistent volume writable and monitor free space throughout the first run.
5. Check the source run, then open **Knowledge → English Wikipedia**. Search
   full words from titles, summaries, Wikidata identifiers and body text.
   The reader shows sections, tables, citations, contributors, license and
   revision links when supplied. Article text is a local projection. Follow
   the revision link for the original rendering.

### Download progress and control

Open the English Wikipedia source under **Source → Sources**. The source
shows the received bytes, percentage, completed parts, average speed for this
attempt and estimated time left. During recovery the downloaded count reflects
local ranges whose hashes have been rechecked. Download completion is followed
by archive validation and import. Check the run status for publication.

- **Pause** keeps the partial file and prevents automatic collection until
  **Resume**. Resume enqueues a new attempt. Enable a disabled source first.
- **Cancel download** discards the incomplete transfer. Published articles
  remain online. **Collect now** can restart it, and the next monthly check
  stays scheduled.
- Keep the same persistent `DATA_DIR/wikipedia` volume across restarts. A
  matching v0.11.0 partial file can be resumed. Back up the data before
  upgrading and run the database migration for the new source progress field.

| Service environment variable | Default | Meaning |
| --- | --- | --- |
| `WIKIPEDIA_DOWNLOAD_PART_MIB` | `128` | Checkpoint part size in MiB, 4–1024 |
| `WIKIPEDIA_DOWNLOAD_CONCURRENCY` | `4` | Maximum simultaneous range requests, 1–16 |
| `WIKIPEDIA_DOWNLOAD_LIMIT_BPS` | `0` | Combined bytes per second across workers, zero for unlimited |

Set these values before starting the service. For example, `10485760` caps
the transfer at 10 MiB/s. Changing the part size starts a fresh partial file.
Changing concurrency or the rate cap keeps the existing checkpoints.

### Updating and recovering

Every new edition downloads one tar.gz bundle. Singularity groups adjacent
missing parts into long HTTP range requests and writes directly to a single
sparse `.part` file using positional writes. This avoids a separate merge copy.
The file's apparent size is not a progress indicator. The coordinator shares
a short-lived signed URL for new requests, refreshes it as needed and never
persists it. Per-range retries continue from the first missing byte, up to
two retries before returning to the collection queue.

The `.part.meta` checkpoint records object identity and per-part SHA-256
hashes. The default size syncs each completed part. For objects exceeding
2,048 parts, intermediate checkpoints can batch multiple parts. A graceful
pause also records partial prefixes. Following a crash, bytes since the last
durable checkpoint may be downloaded again. A changed version, size or ETag
invalidates the previous partial download. A local hash mismatch invalidates
only that range. The client rejects a wrong response interval before writing.
Disk preflight uses `df -Pk` to compare free space on the target volume with
the remaining compressed bytes. Allow additional space for the database,
WAL and concurrent disk usage.

The importer streams NDJSON
without unpacking files, commits bounded PostgreSQL COPY batches, keeps the
highest revision per page and reuses unchanged revisions. Restarting a load
replays the compressed stream up to its last committed checkpoint. It does not
feed millions of pages into personal item history or embedding queues.

Reader queries see one published inventory at a time. Missing or malformed
records, truncated archives and mismatched counts block publication.
Disabling the source prevents the next batch from committing. Deleting the
source leaves existing editions readable. Use **Switch to previous snapshot**
from the encyclopedia to roll back. The next new upstream edition resumes
the normal cycle. An edition already kept as the rollback target is not
automatically reactivated. Successful publication retires older editions.

The offline backup includes the Wikipedia article payloads, search inputs,
memberships and snapshot progress. The optional compressed download cache
is excluded. Keep a separate copy of `DATA_DIR/wikipedia` if you need to resume
an interrupted import after a restore. Stop writers before copying. Never
replace a partially imported bundle with different data under the same version.
A corrupt archive cannot be promoted. Re-fetch the matching edition after
moving the affected cache file aside or wait for a new snapshot.

See the [Snapshot API](https://enterprise.wikimedia.com/docs/snapshot/) and
[Structured Contents data dictionary](https://enterprise.wikimedia.com/docs/data-dictionary/).
The upstream format is in beta. Retain attribution and the license information
attached to each article when reusing it.
