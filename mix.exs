defmodule Greenlight.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/samrat/greenlight"

  def project do
    [
      app: :greenlight,
      version: @version,
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Self-hosted feature flags for Elixir & Phoenix with Ecto schema discovery, runtime rules, JSON payloads, audit rollback, a standalone LiveView dashboard, and an MCP server.",
      source_url: @source_url,
      homepage_url: @source_url,
      package: package(),
      docs: [
        main: "readme",
        extras: ["README.md", "LICENSE"],
        source_url: @source_url,
        source_ref: "v#{@version}"
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp package do
    [
      name: "greenlight",
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE),
      links: %{
        "GitHub" => @source_url,
        "Built by OctoCut" => "https://octocut.com"
      }
    ]
  end

  defp deps do
    [
      {:ecto_sql, "~> 3.10"},
      {:phoenix, "~> 1.7"},
      {:phoenix_live_view, "~> 1.0"},
      {:phoenix_pubsub, "~> 2.1"},
      {:jason, "~> 1.2"}
    ]
  end
end
