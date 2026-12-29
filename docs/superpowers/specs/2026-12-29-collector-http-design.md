# Collector HTTP transport

Fetch one bounded metadata page at a time. Separate a request from its pure parser so an archived page can be parsed again without a second request. RSS and Trending accept ETag and Last-Modified validators. The request must actually contain a validator before a 304 can count as unchanged. Credential-bearing requests do not reuse validators. Stars scans each page because the first page alone cannot certify an entire mutable inventory.

Send no redirects. RSS retains host validation and address pinning. GitHub requests retain the shared quota check. Exclude credentials and arbitrary response headers from page metadata. Map Retry-After seconds or GMT dates on 403, 429 and 503 responses to bounded worker delays. An exhausted GitHub quota can supply a reset time.

Metadata has a 4 MiB default and a 16 MiB upper bound. Large files use a separate download API with an explicit byte limit, a deadline and an optional expected SHA-256. Acknowledge each stream chunk only after a successful bounded write. Publish by creating a hard link to a finished temporary sibling in a trusted staging directory. An existing target is preserved. A failed transfer, non-200 response, digest mismatch or publish failure removes the temporary file. On abrupt process termination a staging file may remain and can be discarded after checking for active jobs.
