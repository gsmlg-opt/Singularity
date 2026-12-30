defmodule SingularityWeb.MixProject do
  use Mix.Project

  def project do
    [
      app: :singularity_web,
      version: "0.11.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {SingularityWeb.Application, []},
      extra_applications: [:logger, :runtime_tools]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8"},
      {:phoenix_ecto, "~> 4.7"},
      {:phoenix_html, "~> 4.4"},
      {:phoenix_live_reload, "~> 1.7", only: :dev},
      {:phoenix_live_view, "~> 1.2"},
      {:lazy_html, "~> 0.1"},
      {:mdex, "~> 0.16"},
      {:mdex_native, "~> 0.5"},
      {:mdex_gfm, "~> 0.3"},
      {:duskmoon_phoenix, "2.10.0"},
      {:duskmoon_bundler_runtime, "~> 10.1"},
      {:duskmoon_bundler, "~> 10.1", runtime: Mix.env() != :prod},
      {:telemetry_metrics, "~> 1.2"},
      {:telemetry_poller, "~> 1.3"},
      {:singularity, in_umbrella: true},
      {:gettext, "~> 1.1"},
      {:jason, "~> 1.4"},
      {:bandit, "~> 1.16"}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "assets.setup", "assets.build"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "assets.setup": ["npm.install"],
      "assets.build": ["compile", "duskmoon_bundler.build singularity_web --tailwind"],
      "assets.deploy": [
        "phx.digest.clean",
        "duskmoon_bundler.build singularity_web --tailwind",
        "phx.digest"
      ]
    ]
  end
end
