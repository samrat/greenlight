defmodule Greenlight.Web.Router do
  @moduledoc """
  Router macro for mounting the standalone `Greenlight` LiveView dashboard
  inside any Phoenix router — no LiveDashboard required and zero CSS
  dependencies on the host app.

  ## Usage

      import Greenlight.Web.Router

      scope "/admin" do
        pipe_through [:browser, :require_admin]

        greenlight_dashboard "/flags",
          on_mount: [{MyAppWeb.UserAuth, :ensure_admin}],
          back_link: {"Admin", "/admin"}
      end

  ## Options

    * `:as` - LiveView session/route name (default `:greenlight_dashboard`)
    * `:on_mount` - List of LiveView `on_mount` hooks for authentication/authorization
    * `:back_link` - Optional `{label, href}` tuple rendered in the top bar
    * `:title` - Optional header title (default `"Greenlight"`)
  """

  defmacro greenlight_dashboard(path, opts \\ []) do
    quote bind_quoted: [path: path, opts: opts] do
      session_name = Keyword.get(opts, :as, :greenlight_dashboard)
      on_mount = Keyword.get(opts, :on_mount, [])
      session_opts = Keyword.take(opts, [:back_link, :title])

      Phoenix.Router.scope path, alias: false, as: false do
        Phoenix.LiveView.Router.live_session session_name,
          on_mount: on_mount,
          layout: false,
          session: {Greenlight.Web.Router, :__session__, [session_opts]} do
          Phoenix.LiveView.Router.live("/", Greenlight.Web.DashboardLive, :index,
            as: session_name
          )
        end
      end
    end
  end

  @doc """
  Mounts the Streamable HTTP MCP endpoint (`Greenlight.Web.MCPPlug`) at `path`.

  ## Options

    * `:permissions` - List of allowed tiers from `[:read, :overrides, :admin]` (default `[:read]`)
    * `:actor` - Audit label stamped on `updated_by` for mutations (default `"mcp"`)
  """
  defmacro greenlight_mcp(path, opts \\ []) do
    quote bind_quoted: [path: path, opts: opts] do
      Phoenix.Router.forward(path, Greenlight.Web.MCPPlug, opts)
    end
  end

  @doc false
  def __session__(_conn, opts) do
    back_link =
      case Keyword.get(opts, :back_link) do
        {label, href} when is_binary(label) and is_binary(href) ->
          %{"label" => label, "href" => href}

        _ ->
          nil
      end

    %{
      "greenlight_back_link" => back_link,
      "greenlight_title" => Keyword.get(opts, :title, "Greenlight")
    }
  end
end
