# Managed machine credentials and access history

The JSON API and MCP continue to require a bearer token from a machine client without an Origin header. Each credential grants read access to the entire knowledge base, including earlier revisions. It does not authorize changes. The web application remains a private, single-operator UI. Protect it with authenticated TLS at a reverse proxy such as Caddy mTLS, especially the LiveView socket and all System routes.

## Opt-in

- Existing deployments can keep using `SINGULARITY_AGENT_TOKEN` (at least 32 bytes). Set it via the service environment. To change or remove this token, update the deployment and restart all replicas. The browser cannot reveal or change this value.
- Set `SINGULARITY_AGENT_MANAGEMENT=true` only if every user of the private web application may issue agent credentials. This separately enables issuing, rotating, revoking and accepting managed tokens. It works with or without the environment token. Neither setting enabled means HTTP 404 with no database work on the agent endpoints.
- Turning management off suspends managed tokens immediately on restart. Turning it back on reactivates any tokens not revoked. To retire them permanently, revoke them before disabling management. An environment token matching a managed token would independently remain valid. Keep the two sources independent.
- A client uses `Authorization: Bearer <token>` for both endpoints. Browser sessions are never accepted in its place.

## Operator workflow

Go to System → Agent access and add a name identifying the client. Copy its new credential to the client's secret store. The plaintext is sent to this live view once and disappears after dismissal, navigation or one minute. If lost, rotate the credential. Rotation immediately invalidates the previous generation for future requests. Revocation deletes the digest. A stale page cannot revoke or replace a newer generation. Names must be unique among active managed credentials.

Generate 32 random bytes per credential and save a SHA-256 digest. List only the ID, name, generation and timestamps. Neither secret material nor access history is included in logical backups. After a recovery, issue new managed credentials. Database-level backups of these tables must still be protected.

## Access history

Show the 50 most recent events. Keep at most 1,000 in PostgreSQL by replacing the older event in each sequence slot, including across replicas. Sequence gaps can reduce retention. A record contains only its sequence, UTC timestamp, operation, authorization decision or management action and, where applicable, the numerical token ID and generation. Environment and managed authorizations are distinguished. No request bodies, queries, resource IDs, IP addresses, headers, credentials or client names go into event rows.

Authorization events report admission to the API, not the subsequent result of a search, read or RPC. Requests when both modes are disabled, and traffic rejected before the agent pipeline, do not create records. Keep any proxy logs separately configured to exclude secrets and sensitive queries. This rolling history is for operational troubleshooting, not a permanent compliance log.
