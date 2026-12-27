defmodule Hopin.Repo do
  use Ecto.Repo,
    otp_app: :hopin,
    adapter: Ecto.Adapters.Postgres
end
