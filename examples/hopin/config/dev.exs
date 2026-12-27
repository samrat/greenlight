import Config

config :hopin, Hopin.Repo,
  username: System.get_env("PGUSER") || System.get_env("USER") || "postgres",
  password: System.get_env("PGPASSWORD") || "",
  hostname: System.get_env("PGHOST") || "localhost",
  port: String.to_integer(System.get_env("PGPORT") || "5432"),
  database: System.get_env("HOPIN_DB") || "hopin_dev",
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10

config :hopin, HopinWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: String.to_integer(System.get_env("PORT") || "4000")],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base:
    "hopin_dev_secret_key_base_0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ",
  watchers: [],
  live_reload: [
    patterns: [
      ~r"priv/static/(?!uploads/).*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"lib/hopin_web/(controllers|live|components)/.*(ex|heex)$",
      ~r"lib/hopin/feature_flags\.ex$"
    ]
  ]

config :hopin, dev_routes: true

# Flush Greenlight telemetry stats quickly in dev so live counters update fast in /admin/flags
config :greenlight,
  stats_flush_interval_ms: :timer.seconds(10)

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime
