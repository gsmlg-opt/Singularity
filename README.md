# Singularity

A self-hosted, single-user knowledge base built with Elixir, Phoenix LiveView, Duskmoon, PostgreSQL 17 and Styx. Search software projects, IETF RFCs and published books from **Knowledge**.

## Use the library

- **Source → Sources** runs GitHub Trending, GitHub Stars and RFC Editor syncs. The first boot seeds daily Trending sources. GitHub metadata and README refreshes share a rate-limited queue. Set `GITHUB_TOKEN` through the environment if needed. RFC sync requires outbound rsync.
- **Source → Manual** adds any Git address or uploads an EPUB (up to 1000 MiB). Originals are content-addressed in `DATA_DIR/published-books`. For SSH imports set `BOOK_IMPORT_SSH_HOSTS` to comma-separated exact SSH targets and mount the service account's SSH config, known hosts and identity read-only under `/app/.ssh`.
- An item leaving its last complete source gets 30 days before automatic removal. Manual additions, instructions, deprecation decisions and manual labels retain it permanently, even after the annotation is cleared. Empty or incomplete results never prune.
- A failed extraction can be retried in the book view or by uploading the same file again. `Singularity.Knowledge.reconcile_book_files()` reports missing and orphaned files. Review the report before using `cleanup: true`, which removes recognized orphans older than 24 hours.

## Deployment

Run `ghcr.io/gsmlg-dev/singularity` with a published version tag. Set `DATABASE_URL`, `SECRET_KEY_BASE` and `PHX_HOST`. Retain PostgreSQL and a writable persistent volume at `/var/lib/singularity` (`DATA_DIR`). The container migrates before serving on `PORT` (4000). The UI assumes a trusted private network. Restrict access with an authenticated reverse proxy such as Caddy with mTLS.

## Development

Use `devenv up -d` for the local PostgreSQL socket and the web process on port 4120. Check `devenv processes list`. To run a configured source immediately use `devenv shell -- mix singularity.collect <source_id>`.

Run `mix format --check-formatted`, `MIX_ENV=test mix compile --warnings-as-errors` and `mix test` inside the shell. See [conventions](AGENTS.md) and [designs](docs/superpowers/specs/).
