import Config
# This is an opt-in disclosure of query text and item excerpts to the selected
# endpoint. Keep test runs fully local even on hosts with production settings.
if config_env() != :test and System.get_env("EMBEDDING_URL") do
  config :singularity, Singularity.Knowledge.Embeddings,
    url: System.fetch_env!("EMBEDDING_URL"),
    model: System.fetch_env!("EMBEDDING_MODEL"),
    dimensions: String.to_integer(System.fetch_env!("EMBEDDING_DIMENSIONS")),
    api_key: System.get_env("EMBEDDING_API_KEY")
end

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

config :singularity_web, SingularityWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if System.get_env("PHX_SERVER") do
  config :singularity_web, SingularityWeb.Endpoint, server: true
end

if hosts = System.get_env("WEB_CONTENT_HOSTS") do
  config :singularity,
         :web_content_hosts,
         hosts |> String.downcase() |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
end

if hosts = System.get_env("BOOK_IMPORT_SSH_HOSTS") do
  config :singularity,
         :book_import_ssh_hosts,
         hosts |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :singularity_web, SingularityWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$",
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/singularity_web/router\.ex$",
        ~r"lib/singularity_web/(controllers|live|components)/.*\.(ex|heex)$"
      ]
    ]
end

if config_env() == :prod do
  # Synced files (see Singularity.DataDir); mount a persistent volume here.
  config :singularity, :data_dir, System.get_env("DATA_DIR", "/var/lib/singularity")

  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :singularity, Singularity.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  config :singularity_web, SingularityWeb.Endpoint,
    url: [host: System.get_env("PHX_HOST", "localhost")],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## Using releases
  #
  # If you are doing OTP releases, you need to instruct Phoenix
  # to start each relevant endpoint:
  #
  #     config :singularity_web, SingularityWeb.Endpoint, server: true
  #
  # Then you can assemble a release by calling `mix release`.
  # See `mix help release` for more information.

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :singularity_web, SingularityWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :singularity_web, SingularityWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  config :singularity, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")
end

if config_env() != :test do
  config :singularity, Singularity.Knowledge.EmbeddingProfiles,
    providers: JSON.decode!(System.get_env("EMBEDDING_PROVIDERS", "{}"))

  config :singularity,
         :agent_management,
         System.get_env("SINGULARITY_AGENT_MANAGEMENT") in ["true", "1"]

  config :singularity_web, :agent_token, System.get_env("SINGULARITY_AGENT_TOKEN")

  config :singularity, :embedding_passages, System.get_env("EMBEDDING_PASSAGES") in ["true", "1"]

  config :singularity,
         Singularity.Knowledge.Dictionary,
         JSON.decode!(System.get_env("KNOWLEDGE_DICTIONARY", "{}"))

  config :singularity, Singularity.Knowledge.Reranker,
    url: System.get_env("RERANKER_URL"),
    model: System.get_env("RERANKER_MODEL"),
    api_key: System.get_env("RERANKER_API_KEY")
end

# One aggregate cap per English Wikipedia transfer. Zero means unthrottled.
if config_env() != :test do
  integer = fn key, default, allowed ->
    case Integer.parse(System.get_env(key, Integer.to_string(default))) do
      {n, ""} when is_integer(n) ->
        if n in allowed, do: n, else: raise("Invalid #{key}")

      _ ->
        raise "Invalid #{key}"
    end
  end

  config :singularity, Singularity.Download,
    chunk_size: integer.("WIKIPEDIA_DOWNLOAD_PART_MIB", 128, 4..1024) * 1024 * 1024,
    concurrency: integer.("WIKIPEDIA_DOWNLOAD_CONCURRENCY", 4, 1..16),
    limit_bps: integer.("WIKIPEDIA_DOWNLOAD_LIMIT_BPS", 0, 0..1_099_511_627_776)
end
