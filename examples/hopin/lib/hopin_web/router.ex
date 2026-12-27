defmodule HopinWeb.Router do
  use HopinWeb, :router

  import Greenlight.Web.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {HopinWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :greenlight_mcp_auth do
    plug Greenlight.Web.MCPAuth,
      token: {Application, :get_env, [:hopin, :greenlight_mcp_token]},
      permissions: [:read, :write],
      dev_loopback: {Application, :get_env, [:hopin, :dev_routes, false]},
      dev_permissions: [:read, :write, :admin],
      dev_actor: "mcp-local"
  end

  scope "/", HopinWeb do
    pipe_through :browser

    live "/", RideLive, :index
  end

  scope "/admin" do
    pipe_through :browser

    # Demo only: allow_unauthenticated: true skips auth hooks locally.
    # In production, pass on_mount: [{MyAppWeb.UserAuth, :ensure_admin}].
    greenlight_dashboard "/flags",
      allow_unauthenticated: true,
      back_link: {"HopIn App", "/"},
      title: "HopIn · Greenlight"
  end

  scope "/mcp" do
    pipe_through :greenlight_mcp_auth

    greenlight_mcp "/greenlight"
  end
end
