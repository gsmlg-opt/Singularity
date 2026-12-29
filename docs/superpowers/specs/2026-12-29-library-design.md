# Library of documents and articles

Personal documents and articles use the existing items table. Document identity is the SHA-256 of the source bytes. A bookmark and RSS entry with the same normalized URL produce the same article. Feed provenance and manual membership remain independent. A feed is a sliding window, so disappearance from the window never removes an article. Bookmarks retain their target when the site cannot be fetched.

## Import and reading

Source → Manual accepts one document up to 50 MiB or an HTTP(S) bookmark. The original document is staged under DATA_DIR/documents, then renamed to its lowercase digest after the database changes and job insert succeed. The original remains downloadable as an attachment even after extraction fails. Duplicate uploads repair a missing original. Include this directory and the database in backups.

Styx extracts Markdown through Singularity.Documents for TXT, Markdown, HTML, PDF, RTF, DOCX, XLSX, PPTX and ODT files, subject to the extractor's format support. Web articles are stored as plain text from the article, main or body element after removing non-content nodes. The service does not execute page scripts. The last successful text survives a failed refresh. Text must be UTF-8, nonempty and no more than 8 MiB. The existing index includes both kinds' content. Knowledge → Documents and articles shows the latest additions, original or URL, provenance, extraction status and manual retry.

## Feed and network policy

Source → New → RSS / Atom configures one URL and defaults to hourly refresh. RSS 2.0, RSS 1.0 and Atom links are resolved against the feed URL. The SAX parser disables DTDs and entity declarations and rejects nesting beyond 64 levels or more than 250 entries per feed. Malformed entries are skipped. A failed or empty feed follows the common collector error policy. Each valid new article on an approved host gets one extraction job per item. A completed article is refreshed on demand to avoid fetching the full archive each cycle.

WEB_CONTENT_HOSTS is a comma-separated list of explicit trusted public DNS names, for example news.example.org,articles.example.org. Without a match only link storage is available. Both feed and article jobs recheck the allowlist before connecting. Only HTTP and HTTPS on their default ports are permitted. Network requests pin one validated public IPv4 address and refuse redirects. For redirected content save the final URL. The shared web_content queue limits all feeds and article requests together to one job every three seconds. Each job makes one request with a 15 second timeout and a 4 MiB response limit.
