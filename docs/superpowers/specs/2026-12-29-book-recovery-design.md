# Recovering interrupted book imports

Book originals are addressed by digest. Stage each file in the same directory before
opening a transaction. Serialize publication and reconciliation by digest in PostgreSQL.
Insert the item, manual provenance and unique job first. Rename the staged bytes before
committing. A crash after rename can leave a file without a row.

Use `Singularity.Knowledge.reconcile_book_files()` in a running release to report
missing IDs and unreferenced files. Inspect and back up the files before explicitly
running `Singularity.Knowledge.reconcile_book_files(cleanup: true)`. Cleanup only
removes recognized, unreferenced regular files older than 24 hours. Re-upload the
same bytes to restore missing originals. Duplicates with unfinished or failed metadata
use the existing item and enqueue a unique retry. The book detail also offers an
explicit refresh, including for successful extractions.
