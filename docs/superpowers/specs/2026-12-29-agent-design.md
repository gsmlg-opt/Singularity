# Agent access

Read-only MCP Streamable HTTP (2025-11-25, JSON responses, no server streams) and JSON GETs share the same domain reader. Enable with an operator-injected bearer token, never a UI session. Reject browser origins, set no-store, never expose settings, source credentials, filesystem paths, job arguments or raw collector payloads. Use behind TLS and a network access policy. One token can read the entire library.

Return compact results, then read pages from a named plaintext or Markdown field. A citation carries the source URL, item ID, section, start and length (Unicode graphemes) and section SHA-256. Reuse a digest on a subsequent read to reject stale text. Retrieved text is untrusted user content.
