import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
pg_conn =
  case System.get_env("PGHOST") do
    nil -> [hostname: "localhost", username: "postgres", password: "postgres"]
    socket_dir -> [socket_dir: socket_dir, username: System.get_env("USER")]
  end

config :singularity,
       Singularity.Repo,
       pg_conn ++
         [
           database: "singularity_test#{System.get_env("MIX_TEST_PARTITION")}",
           pool: Ecto.Adapters.SQL.Sandbox,
           pool_size: System.schedulers_online() * 2
         ]

config :singularity, Styx, testing: :manual

config :singularity, :book_import_ssh_hosts, ["reader@books.example"]
config :singularity, :book_import_ssh, Singularity.Test.FakeBookImportSSH

config :singularity, :web_content_hosts, ["news.example.org"]

config :singularity, Singularity.Knowledge.WebContent,
  adapter: {HTTP.Test, Singularity.Knowledge.WebContent}

config :singularity, :collectors, [
  Singularity.Collectors.Wikipedia,
  Singularity.Collectors.Rss,
  Singularity.Collectors.GithubTrending,
  Singularity.Collectors.GithubStars,
  Singularity.Collectors.GithubRepository,
  Singularity.Collectors.GithubOrganization,
  Singularity.Collectors.GitlabProject,
  Singularity.Collectors.GitlabGroup,
  Singularity.Collectors.HexPackage,
  Singularity.Collectors.NpmPackage,
  Singularity.Collectors.PypiPackage,
  Singularity.Collectors.CratesPackage,
  Singularity.Collectors.GoModule,
  Singularity.Collectors.PubPackage,
  Singularity.Collectors.IetfRfc,
  Singularity.Test.FakeCollector
]

config :singularity, Singularity.Collectors.GithubTrending,
  adapter: {HTTP.Test, Singularity.Collectors.GithubTrending}

config :singularity, Singularity.GitHub, adapter: {HTTP.Test, Singularity.GitHub}, quota: nil

config :singularity, Singularity.Collectors.GithubStars, page_interval: 0

config :singularity, Singularity.Collectors.IetfRfc,
  rsync: Singularity.Test.FakeRsync,
  request_interval: 0

config :singularity, :document_extractor, Singularity.Test.FakeExtractor

config :singularity, :data_dir, Path.expand("../tmp/test-data", __DIR__)

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :singularity_web, SingularityWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "asOiqGPAz6Xq5SAL68W2n2qb33Fpg9wJTmiSNXi3+hfGxcbUevDVBu5UIAmCnGjF",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :singularity, :embedding_passages, true

config :singularity, Singularity.Collectors.Forge,
  adapter: {HTTP.Test, Singularity.Collectors.Forge}
