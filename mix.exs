defmodule Greenlight.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :greenlight,
      version: @version,
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "Self-hosted feature flags for Elixir & Phoenix with Ecto schema discovery, runtime rules, async-safe tests, and a standalone LiveView dashboard."
    ]
  end

  def application do
    [
      extra_applications: [:logger]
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
