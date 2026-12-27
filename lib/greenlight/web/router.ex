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
    * `:on_mount` - **Required** list of LiveView `on_mount` hooks for authentication/authorization
      (raises at compile time if omitted unless `allow_unauthenticated: true` is passed)
    * `:allow_unauthenticated` - Explicitly opt out of the `on_mount` requirement (default `false`; dev only)
    * `:back_link` - Optional `{label, href}` tuple rendered in the top bar
    * `:title` - Optional header title (default `"Greenlight"`)
    * `:actor` - Optional `{Module, :function}` resolver taking `socket.assigns` and returning an actor string for audit logs (defaults to `current_user.email` / `current_user.id`)
    * `:mcp` - Whether to show MCP Leases management UI in the dashboard (default `true`)
  """

  defmacro greenlight_dashboard(path, opts \\ []) do
    quote bind_quoted: [path: path, opts: opts] do
      session_name = Keyword.get(opts, :as, :greenlight_dashboard)
      on_mount = Keyword.get(opts, :on_mount, [])
      allow_unauthenticated = Keyword.get(opts, :allow_unauthenticated, false)

      if (not is_list(on_mount) or on_mount == []) and not allow_unauthenticated do
        raise ArgumentError, """
        greenlight_dashboard #{inspect(path)} requires a non-empty :on_mount auth hook!

        Phoenix router plugs alone do not protect LiveView WebSocket mounts. Pass an auth hook:

            greenlight_dashboard #{inspect(path)},
              on_mount: [{MyAppWeb.UserAuth, :ensure_admin}]

        Or for local development only, explicitly opt out with `allow_unauthenticated: true`.
        """
      end

      session_opts = Keyword.take(opts, [:back_link, :title, :actor, :mcp])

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

  Fails closed with `403 Forbidden` unless an upstream auth plug assigns
  `:greenlight_mcp_permissions` (or `:greenlight_mcp_auth_verified`), or
  `allow_unauthenticated: true` is explicitly opted into.

  ## Options

    * `:permissions` - Default allowed tiers from `[:read, :write, :admin]` (default `[:read]`)
    * `:actor` - Audit label stamped on `updated_by` / audit logs (default `"mcp"`)
    * `:allowed_origins` - Optional allowlist of cross-origin `Origin` header values
    * `:allow_unauthenticated` - Explicitly bypass fail-closed auth check (default `false`)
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

    actor =
      case Keyword.get(opts, :actor) do
        {mod, fun} when is_atom(mod) and is_atom(fun) ->
          [Atom.to_string(mod), Atom.to_string(fun)]

        _ ->
          nil
      end

    %{
      "greenlight_back_link" => back_link,
      "greenlight_title" => Keyword.get(opts, :title, "Greenlight"),
      "greenlight_actor" => actor,
      "greenlight_mcp_enabled" => Keyword.get(opts, :mcp, true)
    }
  end
end
