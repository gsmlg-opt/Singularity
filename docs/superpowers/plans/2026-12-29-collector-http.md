# Collector HTTP verification

1. Preserve the original fetch interfaces for Stars, Trending and RSS. Add a one-page fetch and a pure parser for each.
2. Exercise RSS and Trending replay, valid and unsolicited 304 responses, authenticated requests, quota reset, bounded Retry-After and mutable Stars pagination with HTTP.Test.
3. Exercise a successful streamed file, existing target conflict, byte cap, failed stream, 404 and digest mismatch. Check cleanup.
4. Re-run existing HTTP, collector, knowledge and worker tests against PostgreSQL, plus format and warning checks.
