# Published books and reading

A published book is one immutable EPUB or PDF original under
`DATA_DIR/published-books/<sha256>.<format>`. Older records without a format are EPUB.
Upload or allowlisted SSH import both use the same staging and deduplication process.
The browser limit is 1,000 MiB. The asynchronous worker fills the existing item content
and attributes. The original is always downloadable, even when extraction fails.

- EPUB text follows the OPF spine. Only local XHTML/HTML entries are read. Each chapter
  is capped at 4 MiB, with a combined 32 MiB and 4,096 chapters. Invalid chapters
  cause extraction to fail rather than silently replacing indexed text with a prefix.
  Covers come from EPUB 3 cover-image or EPUB 2 cover metadata.
- PDF text and metadata go through Singularity.Documents. Extraction accepts up to
  1,000 MiB and uses no OCR. Optional Poppler pdftoppm produces the first-page JPEG.
  A system without Poppler still imports the original and its text.
- Serve local JPEG and PNG covers up to 8 MiB. The web layer uses a book ID and a
  dedicated route. Extracted text is stored for full-text search. The reader shows
  one 12,000-character section at a time, with sanitized Markdown for PDF content.
- Check ISBN-10 and ISBN-13 digits before indexing. Correct title, author or ISBN
  in the detail modal. Manually changed fields survive subsequent extractions.
  The list supports title, author and canonical or hyphenated ISBN lookups.

On upgrade, call `Singularity.Knowledge.backfill_book_content()` inside the running
release to queue older originals. Each successful extraction stamps a version so the
next run skips it. Review failed jobs, restore missing originals and use **Extract
again** on individual records when necessary. Back up the data directory with
PostgreSQL to preserve original bytes.
