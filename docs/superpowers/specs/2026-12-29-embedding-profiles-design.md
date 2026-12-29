# Managed embedding profiles

## Trust and operator setup

System → Embeddings manages models on operator-approved endpoints. The existing
`EMBEDDING_URL`, `EMBEDDING_MODEL`, `EMBEDDING_DIMENSIONS` and optional
`EMBEDDING_API_KEY` still define the initial active model and the provider
named `default`. Deployments without these variables start with local search.

To offer additional providers, set `EMBEDDING_PROVIDERS` to a JSON object such
as `{"backplane":"https://backplane.example.org/v1/embeddings"}`. Use lowercase
letters, digits and underscores, starting with a letter. The name `default`
is reserved. Inject the optional bearer key for that provider using
`EMBEDDING_BACKPLANE_API_KEY`. Prefer TLS. Operators must trust the routing,
logging and data handling of every offered provider for all selectable models.
Configuring these additional endpoints alone never starts outbound requests.

## Lifecycle

- Save a provider, model name and native dimensions (1–8192). Save up to 32
  local profiles. The connection test sends a fixed sample to the provider and
  verifies its response including dimensions. Neither saving nor testing sends
  any library data. Profiles are immutable. Add a replacement, test, switch and
  then remove the older profile.
- Activating a model explicitly authorizes submitting search queries and
  text for indexing. Pause to stop new requests. An in-flight request can
  finish after switching or pausing. Changing the URL behind a provider
  name disables saved profiles for that endpoint until reconfigured.
- Switching preserves vectors for other endpoints, models and widths.
  Rebuilding explicitly drops the active profile's vectors and queues
  a fresh pass. A unique job picks up the current configuration at execution.
  Lexical search stays available. Use a distinct model identifier when the
  weights change. Removing an inactive profile forgets its configuration
  while retaining reusable derived vectors.
- The database holds only provider aliases, derived profile identifiers,
  model names, dimensions and the selection. No endpoints or API keys reach
  the browser, jobs or persisted settings. Operator configuration and managed
  profiles are deployment-specific and excluded from logical backups.
  Reconfigure on a new host. A configured environment default will be used
  after recovery.
