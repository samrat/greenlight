import Config

config :hopin,
  ecto_repos: [Hopin.Repo],
  generators: [binary_id: true]

config :hopin, HopinWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: HopinWeb.ErrorHTML, json: HopinWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Hopin.PubSub,
  live_view: [signing_salt: "hopin_lv_salt_9k2m"]

config :greenlight,
  repo: Hopin.Repo,
  pubsub: Hopin.PubSub,
  flags: Hopin.FeatureFlags,
  entities: [
    rider: Hopin.Accounts.Rider,
    company: [schema: Hopin.Accounts.Company, title: "Companies"],
    city: [schema: Hopin.Markets.City, title: "Cities"]
  ]

config :phoenix, :json_library, Jason

config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

import_config "#{config_env()}.exs"
