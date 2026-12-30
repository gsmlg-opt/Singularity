# This file is responsible for configuring your umbrella
# and **all applications** and their dependencies with the
# help of the Config module.
#
# Note that all applications in your umbrella share the
# same configuration and dependencies, which is why they
# all use the same configuration file. If you want different
# configurations or dependencies per app, it is best to
# move said applications out of the umbrella.
import Config

# Configure Mix tasks and generators
config :singularity,
  ecto_repos: [Singularity.Repo]

config :singularity, Styx,
  repo: Singularity.Repo,
  # Requests to one site share a queue and its rate limit (see the fetch rate limits spec).
  queues: [
    default: 5,
    collect: 1,
    book_import: 1,
    embeddings: [limit: 1, rate_limit: [allowed: 1, period: 1]],
    wikimedia: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    web_content: [limit: 1, rate_limit: [allowed: 1, period: 3]],
    github_web: [limit: 1, rate_limit: [allowed: 1, period: 30]],
    github_api: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    gitlab_api: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    hex_package: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    npm_package: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    pypi_package: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    crates_package: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    go_module: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    pub_package: [limit: 1, rate_limit: [allowed: 1, period: 2]],
    rfc_editor: [limit: 1, rate_limit: [allowed: 1, period: 60]]
  ],
  plugins: [
    {Styx.Pruner, max_age: 60 * 60 * 24 * 7},
    {Styx.Lifeline, rescue_after: {30, :minutes}},
    {Styx.Cron,
     crontab: [
       {"* * * * *", Singularity.Collection.ScheduleWorker},
       {"* * * * *", Singularity.Knowledge.ChunkWorker},
       {"* * * * *", Singularity.Knowledge.EmbeddingWorker},
       {"0 3 * * *", Singularity.Knowledge.PurgeWorker},
       {"15 * * * *", Singularity.Knowledge.ReadmeRefreshWorker}
     ]}
  ]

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
  Singularity.Collectors.IetfRfc
]

config :singularity_web,
  ecto_repos: [Singularity.Repo],
  generators: [context_app: :singularity]

config :singularity_web, SingularityWeb.Gettext, default_locale: "en"

# Configures the endpoint
config :singularity_web, SingularityWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: SingularityWeb.ErrorHTML, json: SingularityWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Singularity.PubSub,
  live_view: [signing_salt: "96PO8N8z"]

# Configure duskmoon_bundler (JS via bun, CSS via tailwind v4)
singularity_root = Path.expand("..", __DIR__)
web_root = Path.join(singularity_root, "apps/singularity_web")

config :duskmoon_bundler, :singularity_web,
  entry: Path.join(web_root, "assets/js/app.js"),
  root: Path.join(web_root, "assets"),
  outdir: Path.join(web_root, "priv/static/assets"),
  resolve_dirs: Enum.map(["apps", "deps"], &Path.join(singularity_root, &1)),
  external: ~w(/fonts/* /images/*),
  sourcemap: :hidden,
  tailwind: [
    css: Path.join(web_root, "assets/css/app.css"),
    sources: [
      %{base: Path.join(web_root, "lib"), pattern: "**/*.{ex,heex}"},
      %{base: Path.join(web_root, "assets"), pattern: "**/*.{css,js,ts,jsx,tsx}"},
      %{
        base: Path.join(singularity_root, "deps/duskmoon_phoenix/lib"),
        pattern: "**/*.{ex,heex}"
      },
      %{
        base: Path.join(singularity_root, "deps/duskmoon_phoenix/assets/js"),
        pattern: "**/*.{js,ts,jsx,tsx}"
      }
    ]
  ],
  server: [
    prefix: "/assets",
    watch_dirs: [
      Path.join(web_root, "lib"),
      Path.join(web_root, "assets"),
      Path.join(singularity_root, "deps/duskmoon_phoenix/lib"),
      Path.join(singularity_root, "deps/duskmoon_phoenix/assets/js")
    ]
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"
