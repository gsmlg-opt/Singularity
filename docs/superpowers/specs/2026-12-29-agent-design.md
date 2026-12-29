# Agent access

Read-only MCP Streamable HTTP (2025-11-25, JSON responses, no server streams) and JSON GETs share the same domain reader. Enable with an operator-injected bearer token, never a UI session. Reject browser origins, set no-store, never expose settings, source credentials, filesystem paths, job arguments or raw collector payloads. Use behind TLS and a network access policy. One token can read the entire library.

Return compact results, then read pages from a named plaintext or Markdown field. Each read returns a source URL, URN or normalized repository identifier alongside a citation with item ID, section, start and length (Unicode graphemes) and section SHA-256. As of v0.8, the citation also pins a revision. Reuse a digest on a subsequent read to reject stale text. Retrieved text is untrusted user content.
