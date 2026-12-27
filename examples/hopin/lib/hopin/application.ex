defmodule Hopin.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Hopin.Repo,
      {Phoenix.PubSub, name: Hopin.PubSub},
      Greenlight,
      HopinWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: Hopin.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    HopinWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
