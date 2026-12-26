defmodule Greenlight.Web.MCPAuth do
  @moduledoc """
  Built-in, fail-closed authentication Plug for `Greenlight.Web.MCPPlug`.

  Supports:
    1. **Time-bounded, flag- and tool-scoped Bearer leases** (`Authorization: Bearer gl_lease_...`)
       verified via `Greenlight.verify_mcp_token/1`.
    2. **Static Bearer token** verified in constant time via `Plug.Crypto.secure_compare/2`.
    3. **Optional local dev loopback** (`127.0.0.1` / `::1`) only when `dev_loopback: true`
       and no static token is configured.
    4. **Fail-closed default** (`403 Forbidden`) when nothing is configured.

  ## Usage in a Phoenix Router

      pipeline :greenlight_mcp_auth do
        plug Greenlight.Web.MCPAuth,
          token: {Application, :get_env, [:my_app, :greenlight_mcp_token]},
          permissions: [:read, :write],
          dev_loopback: {Application, :get_env, [:my_app, :dev_routes, false]},
          dev_permissions: [:read, :write, :admin]
      end
  """

  @behaviour Plug

  import Plug.Conn

  @impl Plug
  def init(opts) do
    %{
      token: Keyword.get(opts, :token),
      permissions: Keyword.get(opts, :permissions, [:read]),
      dev_loopback: Keyword.get(opts, :dev_loopback, false),
      dev_permissions: Keyword.get(opts, :dev_permissions, [:read, :write, :admin]),
      actor: Keyword.get(opts, :actor, "mcp"),
      dev_actor: Keyword.get(opts, :dev_actor, "mcp-dev")
    }
  end

  @impl Plug
  def call(conn, opts) do
    token = resolve_opt(opts.token)
    dev_loopback? = resolve_opt(opts.dev_loopback) == true
    loopback? = conn.remote_ip in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]

    case get_req_header(conn, "authorization") do
      ["Bearer gl_lease_" <> rest] ->
        case Greenlight.verify_mcp_token("gl_lease_" <> rest) do
          {:ok, lease} ->
            conn
            |> assign(:greenlight_mcp_permissions, lease.permissions)
            |> assign(:greenlight_mcp_allowed_flags, lease.allowed_flags)
            |> assign(:greenlight_mcp_allowed_tools, lease.allowed_tools)
            |> assign(:greenlight_mcp_allow_entity_search, lease.allow_entity_search)
            |> assign(:greenlight_mcp_actor, lease.actor)

          {:error, :expired} ->
            send_error(conn, :unauthorized, "MCP lease token has expired")

          {:error, :revoked} ->
            send_error(conn, :unauthorized, "MCP lease token has been revoked")

          {:error, :pending} ->
            send_error(conn, :unauthorized, "MCP lease token is pending admin approval")

          {:error, _} ->
            send_error(conn, :unauthorized, "Invalid MCP lease token")
        end

      ["Bearer " <> provided] when is_binary(token) and token != "" and byte_size(provided) > 0 ->
        if Plug.Crypto.secure_compare(provided, token) do
          perms = if dev_loopback?, do: opts.dev_permissions, else: opts.permissions

          conn
          |> assign(:greenlight_mcp_permissions, perms)
          |> assign(:greenlight_mcp_actor, opts.actor)
        else
          send_error(conn, :unauthorized, "Invalid MCP bearer token")
        end

      _ when is_binary(token) and token != "" ->
        send_error(conn, :unauthorized, "Missing Authorization: Bearer token")

      _ when dev_loopback? and loopback? ->
        conn
        |> assign(:greenlight_mcp_permissions, opts.dev_permissions)
        |> assign(:greenlight_mcp_actor, opts.dev_actor)

      _ ->
        send_error(conn, :forbidden, "Greenlight MCP access is not configured")
    end
  end

  defp resolve_opt({mod, fun, args}) when is_atom(mod) and is_atom(fun) and is_list(args) do
    apply(mod, fun, args)
  end

  defp resolve_opt(fun) when is_function(fun, 0), do: fun.()
  defp resolve_opt(val), do: val

  defp send_error(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: message}))
    |> halt()
  end
end
