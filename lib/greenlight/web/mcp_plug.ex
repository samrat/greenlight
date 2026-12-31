defmodule Greenlight.Web.MCPPlug do
  @moduledoc """
  Zero-dependency Streamable HTTP MCP (Model Context Protocol, JSON-RPC 2.0)
  Plug for `Greenlight`, supporting:

    * **Header-only Bearer Leases** (`Authorization: Bearer gl_lease_...`) for
      autonomous/headless agents, scoped by flag, tool allowlist, PII search,
      and expiration.
    * **Session-Bound Out-of-Band Browser Approval** (`Mcp-Session-Id` +
      `request_elevation` → admin clicks **Approve** in `/admin/flags`) so
      interactive chat sessions can elevate temporarily without any secret
      ever entering the LLM prompt or transcript.

  ## Permission Tiers

    * `:read` (default) — Read-only inspection, evaluation debugging, entity search, and AST audit.
    * `:write` — Per-entity ON/OFF overrides and segment membership changes.
    * `:admin` — Global toggles, creating flags, payloads, attaching segments, rules, rollouts, and rollbacks.
  """

  @behaviour Plug

  import Plug.Conn

  @default_protocol_version "2025-03-26"
  @supported_protocol_versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @server_name "greenlight"
  @server_version "0.1.0"
  @max_body_bytes 262_144
  @mutating_tools ~w(set_override delete_override add_segment_member remove_segment_member create_flag set_global set_payload rollback_flag attach_segment detach_segment add_rule set_rollout)

  def mutating_tools, do: @mutating_tools

  @impl Plug
  def init(opts) do
    %{
      permissions: opts |> Keyword.get(:permissions, [:read]) |> normalize_permissions(),
      allowed_flags: opts |> Keyword.get(:allowed_flags, []) |> normalize_flag_list(),
      allowed_tools: opts |> Keyword.get(:allowed_tools, []) |> normalize_flag_list(),
      allow_entity_search: Keyword.get(opts, :allow_entity_search, true),
      actor: Keyword.get(opts, :actor, "mcp"),
      allow_unauthenticated: Keyword.get(opts, :allow_unauthenticated, false),
      allowed_origins: Keyword.get(opts, :allowed_origins, []),
      dashboard_path: Keyword.get(opts, :dashboard_path, "/admin/flags")
    }
  end

  @impl Plug
  def call(%Plug.Conn{method: "POST"} = conn, opts) do
    with :ok <- verify_auth_present(conn, opts),
         :ok <- verify_origin(conn, opts),
         :ok <- verify_json_content_type(conn) do
      permissions =
        case conn.assigns[:greenlight_mcp_permissions] do
          list when is_list(list) -> normalize_permissions(list)
          _ -> opts.permissions
        end

      allowed_flags =
        case conn.assigns[:greenlight_mcp_allowed_flags] do
          list when is_list(list) -> normalize_flag_list(list)
          _ -> opts.allowed_flags
        end

      allowed_tools =
        case conn.assigns[:greenlight_mcp_allowed_tools] do
          list when is_list(list) -> normalize_flag_list(list)
          _ -> opts.allowed_tools
        end

      allow_entity_search =
        case Map.fetch(conn.assigns, :greenlight_mcp_allow_entity_search) do
          {:ok, val} when is_boolean(val) -> val
          _ -> opts.allow_entity_search
        end

      actor =
        case conn.assigns[:greenlight_mcp_actor] do
          val when is_binary(val) and val != "" -> val
          _ -> opts.actor
        end

      session_id =
        case get_req_header(conn, "mcp-session-id") do
          [sid | _] when is_binary(sid) and sid != "" -> String.trim(sid)
          _ -> nil
        end

      session_lease =
        case Greenlight.verify_mcp_session(session_id) do
          {:ok, lease} -> lease
          :none -> nil
        end

      base_ctx = %{
        permissions: permissions,
        allowed_flags: allowed_flags,
        allowed_tools: allowed_tools,
        allow_entity_search: allow_entity_search,
        actor: actor,
        session_id: session_id,
        dashboard_path: opts.dashboard_path,
        session_lease: session_lease
      }

      case read_json_body(conn) do
        {:ok, %{"jsonrpc" => "2.0", "method" => method} = req, conn} ->
          handle_rpc(conn, method, Map.get(req, "params") || %{}, Map.get(req, "id"), base_ctx)

        {:ok, _other, conn} ->
          send_rpc_error(conn, nil, -32600, "Invalid Request: expected JSON-RPC 2.0 object")

        {:error, :too_large, conn} ->
          send_http_error(conn, 413, "Request body exceeds maximum size")

        {:error, conn} ->
          send_rpc_error(conn, nil, -32700, "Parse error: invalid JSON body")
      end
    else
      {:error, status, msg} ->
        send_http_error(conn, status, msg)
    end
  end

  def call(conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> put_resp_content_type("application/json")
    |> send_resp(405, Jason.encode!(%{error: "Method not allowed; use POST for MCP JSON-RPC"}))
    |> halt()
  end

  defp verify_auth_present(conn, opts) do
    authenticated? =
      opts.allow_unauthenticated or
        is_list(conn.assigns[:greenlight_mcp_permissions]) or
        conn.assigns[:greenlight_mcp_auth_verified] == true

    if authenticated? do
      :ok
    else
      {:error, 403,
       "Greenlight MCP endpoint failed closed: mount behind an auth plug that assigns :greenlight_mcp_permissions (or pass allow_unauthenticated: true)"}
    end
  end

  defp verify_origin(conn, opts) do
    case get_req_header(conn, "origin") do
      [] ->
        :ok

      [origin | _] ->
        origin_host = origin |> URI.parse() |> Map.get(:host)

        allowed? =
          origin in opts.allowed_origins or
            (is_binary(origin_host) and origin_host == conn.host)

        if allowed? do
          :ok
        else
          {:error, 403, "Forbidden: cross-origin MCP request rejected"}
        end
    end
  end

  defp verify_json_content_type(conn) do
    case get_req_header(conn, "content-type") do
      [ct | _] ->
        media_type = ct |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

        if media_type == "application/json" do
          :ok
        else
          {:error, 415, "Unsupported Media Type: expected Content-Type: application/json"}
        end

      [] ->
        {:error, 415, "Unsupported Media Type: missing Content-Type: application/json"}
    end
  end

  defp send_http_error(conn, status, msg) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: msg}))
    |> halt()
  end

  # ---------------------------------------------------------------------------
  # JSON-RPC Handlers
  # ---------------------------------------------------------------------------

  defp handle_rpc(conn, "notifications/" <> _, _params, nil, _ctx) do
    conn
    |> send_resp(202, "")
    |> halt()
  end

  defp handle_rpc(conn, "initialize", params, id, ctx) do
    requested = Map.get(params, "protocolVersion")

    negotiated =
      if requested in @supported_protocol_versions,
        do: requested,
        else: @default_protocol_version

    session_id =
      ctx.session_id ||
        "gl_sess_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)

    result = %{
      protocolVersion: negotiated,
      capabilities: %{tools: %{}},
      serverInfo: %{name: @server_name, version: @server_version}
    }

    conn
    |> put_resp_header("mcp-session-id", session_id)
    |> send_rpc_result(id, result)
  end

  defp handle_rpc(conn, "ping", _params, id, _ctx) do
    send_rpc_result(conn, id, %{})
  end

  defp handle_rpc(conn, "tools/list", _params, id, base_ctx) do
    tools =
      all_tools()
      |> Enum.filter(fn tool ->
        tool_visible?(tool, base_ctx) or
          (base_ctx.session_lease != nil and tool_visible?(tool, base_ctx.session_lease))
      end)
      |> Enum.map(&Map.take(&1, [:name, :description, :inputSchema]))

    send_rpc_result(conn, id, %{tools: tools})
  end

  defp handle_rpc(conn, "tools/call", %{"name" => name} = params, id, base_ctx) do
    args = Map.get(params, "arguments") || %{}

    with {:ok, tool} <- find_tool(name),
         {:ok, effective_ctx} <- authorize_tool_call(tool, args, base_ctx) do
      execute_and_respond(conn, id, tool, args, Map.put(effective_ctx, :conn, conn))
    else
      {:error, :unknown_tool} ->
        send_rpc_error(conn, id, -32601, "Unknown tool: #{name}")

      {:error, :forbidden, tier} ->
        emit_telemetry(name, tier, base_ctx.actor, :forbidden)

        send_rpc_error(
          conn,
          id,
          -32001,
          "Permission denied: tool #{name} requires :#{tier} permission (use request_elevation for out-of-band browser approval)"
        )

      {:error, :out_of_scope, msg} ->
        emit_telemetry(name, :scope, base_ctx.actor, :forbidden)
        send_rpc_error(conn, id, -32001, msg)
    end
  end

  defp handle_rpc(conn, "tools/call", _params, id, _ctx) do
    send_rpc_error(conn, id, -32602, "Invalid params: missing tool name")
  end

  defp handle_rpc(conn, _method, _params, nil, _ctx) do
    conn |> send_resp(202, "") |> halt()
  end

  defp handle_rpc(conn, method, _params, id, _ctx) do
    send_rpc_error(conn, id, -32601, "Method not found: #{method}")
  end

  defp find_tool(name) do
    case Enum.find(all_tools(), &(&1.name == name)) do
      nil -> {:error, :unknown_tool}
      tool -> {:ok, tool}
    end
  end

  defp tool_visible?(tool, ctx) do
    tool.tier in ctx.permissions and
      check_tool_allowlist(tool, ctx) == :ok and
      check_entity_search(tool, ctx) == :ok
  end

  defp authorize_tool_call(tool, args, base_ctx) do
    case base_ctx.session_lease do
      nil ->
        case authorize_against_ctx(tool, args, base_ctx) do
          :ok -> {:ok, base_ctx}
          err -> err
        end

      lease ->
        merged_lease =
          lease
          |> Map.put(:session_id, base_ctx.session_id)
          |> Map.put(:dashboard_path, base_ctx.dashboard_path)

        case authorize_against_ctx(tool, args, merged_lease) do
          :ok ->
            {:ok, merged_lease}

          lease_err ->
            case authorize_against_ctx(tool, args, base_ctx) do
              :ok -> {:ok, base_ctx}
              base_err -> if match?({:error, :out_of_scope, _}, lease_err), do: lease_err, else: base_err
            end
        end
    end
  end

  defp authorize_against_ctx(tool, args, ctx) do
    with :ok <- check_permission(tool, ctx),
         :ok <- check_tool_allowlist(tool, ctx),
         :ok <- check_entity_search(tool, ctx),
         :ok <- check_flag_scope(tool, args, ctx) do
      :ok
    end
  end

  defp check_permission(%{tier: tier}, %{permissions: permissions}) do
    if tier in permissions, do: :ok, else: {:error, :forbidden, tier}
  end

  defp check_tool_allowlist(%{tier: :read}, _ctx), do: :ok
  defp check_tool_allowlist(_tool, %{allowed_tools: []}), do: :ok

  defp check_tool_allowlist(%{name: name}, %{allowed_tools: allowed}) do
    if name in allowed do
      :ok
    else
      {:error, :out_of_scope,
       "Tool denied: lease is restricted to mutating tools [#{Enum.join(allowed, ", ")}] (requested #{inspect(name)})"}
    end
  end

  defp check_entity_search(%{name: name}, %{allow_entity_search: false})
       when name in ["search_entities", "flags_for_entity"] do
    {:error, :out_of_scope,
     "Scope denied: lease does not permit customer entity/PII search (#{name})"}
  end

  defp check_entity_search(_tool, _ctx), do: :ok

  defp check_flag_scope(_tool, _args, %{allowed_flags: []}), do: :ok

  defp check_flag_scope(%{name: "create_flag"}, _args, %{allowed_flags: allowed}) do
    {:error, :out_of_scope,
     "Scope denied: lease is restricted to existing flags [#{Enum.join(allowed, ", ")}] and cannot create new flags"}
  end

  defp check_flag_scope(%{name: name}, %{"segment" => seg}, %{allowed_flags: allowed})
       when name in ["add_segment_member", "remove_segment_member"] and is_binary(seg) do
    case Greenlight.get_segment(seg) do
      nil ->
        {:error, :out_of_scope,
         "Scope denied: flag-scoped lease cannot mutate unknown segment #{inspect(seg)}"}

      %{flag_keys: flag_keys} ->
        if flag_keys != [] and Enum.all?(flag_keys, &(&1 in allowed)) do
          :ok
        else
          {:error, :out_of_scope,
           "Scope denied: segment #{inspect(seg)} is shared or not exclusively attached to lease flags [#{Enum.join(allowed, ", ")}]"}
        end
    end
  end

  defp check_flag_scope(%{name: "rollback_flag"}, %{"audit_log_id" => id}, %{
         allowed_flags: allowed
       })
       when is_binary(id) do
    case Greenlight.get_audit_log(id) do
      nil ->
        :ok

      %{flag_key: flag_key} ->
        if flag_key in allowed do
          :ok
        else
          {:error, :out_of_scope,
           "Scope denied: lease is restricted to flags [#{Enum.join(allowed, ", ")}] (audit log belongs to #{inspect(flag_key)})"}
        end
    end
  end

  defp check_flag_scope(_tool, %{"flag" => flag}, %{allowed_flags: allowed})
       when is_binary(flag) do
    normalized = flag |> String.trim() |> String.downcase()

    if normalized in allowed do
      :ok
    else
      {:error, :out_of_scope,
       "Scope denied: lease is restricted to flags [#{Enum.join(allowed, ", ")}] (requested #{inspect(normalized)})"}
    end
  end

  defp check_flag_scope(_tool, _args, _ctx), do: :ok

  defp execute_and_respond(conn, id, %{name: name, tier: tier}, args, ctx) do
    case run_tool(name, args, ctx) do
      {:ok, payload} ->
        emit_telemetry(name, tier, ctx.actor, :ok)

        send_rpc_result(conn, id, %{
          content: [%{type: "text", text: Jason.encode!(payload)}],
          isError: false
        })

      {:error, message} ->
        emit_telemetry(name, tier, ctx.actor, :error)

        send_rpc_result(conn, id, %{
          content: [%{type: "text", text: Jason.encode!(%{error: message})}],
          isError: true
        })
    end
  end

  # ---------------------------------------------------------------------------
  # Tool Implementations
  # ---------------------------------------------------------------------------

  # --- :read ---

  defp run_tool("list_flags", _args, %{allowed_flags: allowed}) do
    flags =
      Greenlight.list_flags()
      |> then(fn list ->
        if allowed == [], do: list, else: Enum.filter(list, &(&1.key in allowed))
      end)
      |> Enum.map(fn f ->
        %{
          key: f.key,
          description: f.description,
          enabled: f.enabled,
          payload: f.payload,
          group: f.resolved_group,
          requires: f.requires,
          required_by: f.required_by,
          registered: f.registered?,
          rollout_percentage: f.rollout_percentage,
          rollout_by: f.rollout_by,
          override_count: length(f.overrides),
          segment_keys: f.segment_keys,
          rule_count: length(f.rules),
          health: f.health,
          stats: serialize_stats(f.stats)
        }
      end)

    {:ok, %{flags: flags}}
  end

  defp run_tool("get_flag", %{"flag" => flag_key}, _ctx) do
    case Greenlight.get_flag(flag_key) do
      nil ->
        {:error, "Flag #{inspect(flag_key)} not found"}

      f ->
        {:ok,
         %{
           key: f.key,
           description: f.description,
           enabled: f.enabled,
           payload: f.payload,
           group: f.resolved_group,
           requires: f.requires,
           required_by: f.required_by,
           registered: f.registered?,
           rollout_percentage: f.rollout_percentage,
           rollout_by: f.rollout_by,
           segment_keys: f.segment_keys,
           rules: f.rules,
           health: f.health,
           stats: serialize_stats(f.stats),
           overrides:
             Enum.map(f.overrides, fn o ->
               %{
                 entity_type: o.entity_type,
                 entity_id: o.entity_id,
                 label: o.entity.label,
                 enabled: o.enabled,
                 payload: o.payload,
                 note: o.note,
                 updated_by: o.updated_by
               }
             end)
         }}
    end
  end

  defp run_tool("evaluate_flag", %{"flag" => flag_key} = args, _ctx) do
    entities_map = Map.get(args, "entities") || %{}

    opts =
      entities_map
      |> Enum.map(fn {type, id} -> {"#{type}_id", id} end)
      |> Keyword.put(:track, false)

    {enabled?, resolved_payload, reason} = Greenlight.evaluate_payload(flag_key, opts)

    {:ok,
     %{
       flag: to_string(flag_key),
       enabled: enabled?,
       payload: resolved_payload,
       reason: Greenlight.format_reason(reason)
     }}
  end

  defp run_tool("search_entities", %{"entity_type" => type} = args, _ctx) do
    query = Map.get(args, "query", "")
    limit = clamp_limit(Map.get(args, "limit", 10))
    results = Greenlight.search_entities(type, query, limit)

    {:ok, %{entity_type: type, results: results}}
  end

  defp run_tool("flags_for_entity", %{"entity_type" => type, "entity_id" => id}, %{
         allowed_flags: allowed
       }) do
    case Greenlight.flags_for_entity(type, id) do
      {:ok, %{entity: entity, related_entities: related_entities, flags: rows}} ->
        scoped_rows =
          if allowed == [], do: rows, else: Enum.filter(rows, &(&1.flag.key in allowed))

        {:ok,
         %{
           entity: entity,
           related_entities: related_entities,
           flags:
             Enum.map(scoped_rows, fn r ->
               %{
                 key: r.flag.key,
                 effective_enabled: r.effective_enabled,
                 effective_payload: r.effective_payload,
                 reason: Greenlight.format_reason(r.reason),
                 direct_override:
                   case r.override do
                     nil -> nil
                     o -> %{enabled: o.enabled, payload: o.payload, note: o.note}
                   end
               }
             end)
         }}

      {:error, :not_found} ->
        {:error, "Entity #{type}:#{id} not found"}
    end
  end

  defp run_tool("list_segments", _args, %{allowed_flags: allowed}) do
    segments =
      Greenlight.list_segments()
      |> then(fn list ->
        if allowed == [] do
          list
        else
          Enum.filter(list, fn s -> Enum.any?(s.flag_keys, &(&1 in allowed)) end)
        end
      end)
      |> Enum.map(fn s ->
        visible_flags =
          if allowed == [], do: s.flag_keys, else: Enum.filter(s.flag_keys, &(&1 in allowed))

        %{
          key: s.key,
          name: s.name,
          description: s.description,
          rules: s.rules,
          flag_keys: visible_flags,
          members:
            Enum.map(s.members, fn m ->
              %{entity_type: m.entity_type, entity_id: m.entity_id, label: m.entity.label}
            end)
        }
      end)

    {:ok, %{segments: segments}}
  end

  defp run_tool("audit_flags", args, _ctx) do
    raw_paths =
      case Map.get(args, "paths") do
        list when is_list(list) and list != [] -> list
        _ -> ["lib"]
      end

    case Greenlight.Audit.validate_mcp_paths(raw_paths) do
      {:ok, safe_paths} ->
        report = Greenlight.Audit.run(paths: safe_paths, include_db: true)
        {:ok, Map.take(report, [:active, :unregistered, :stale])}

      {:error, msg} ->
        {:error, msg}
    end
  end

  defp run_tool("list_audit_logs", args, %{allowed_flags: allowed}) do
    flag = Map.get(args, "flag")
    limit = clamp_limit(Map.get(args, "limit", 20))

    entries =
      Greenlight.list_audit_logs(flag: flag, allowed_flags: allowed, limit: limit)
      |> Enum.map(fn e ->
        %{
          id: e.id,
          flag_key: e.flag_key,
          action: e.action,
          actor: e.actor,
          summary: e.summary,
          diff: e.diff,
          can_rollback: e.can_rollback?,
          inserted_at: DateTime.to_iso8601(e.inserted_at)
        }
      end)

    {:ok, %{audit_logs: entries}}
  end

  defp run_tool("request_elevation", args, %{
         session_id: session_id,
         dashboard_path: dashboard_path,
         conn: conn
       }) do
    if not is_binary(session_id) or session_id == "" do
      {:error,
       "Session elevation requires an Mcp-Session-Id header from initialize. Re-initialize the MCP session or use an Authorization: Bearer gl_lease_... header."}
    else
      access = Map.get(args, "access", "write")

      perms =
        case access do
          "admin" -> ["read", "write", "admin"]
          _ -> ["read", "write"]
        end

      allowed_flags =
        case Map.get(args, "flag") do
          flag when is_binary(flag) and flag != "" -> [flag]
          _ -> []
        end

      allowed_tools =
        case Map.get(args, "tools") do
          list when is_list(list) -> Enum.map(list, &to_string/1)
          _ -> []
        end

      reason = Map.get(args, "reason") || "Requested temporary MCP elevation"
      ttl = Map.get(args, "ttl_minutes") || 60
      label = Map.get(args, "label") || "MCP Session Elevation"

      attrs = %{
        label: label,
        permissions: perms,
        allowed_flags: allowed_flags,
        allowed_tools: allowed_tools,
        allow_entity_search: Map.get(args, "allow_entity_search", false),
        ttl_minutes: ttl,
        reason: reason
      }

      case Greenlight.request_session_elevation(session_id, attrs) do
        {:ok, record} ->
          approval_url = build_approval_url(conn, dashboard_path, record.id)

          {:ok,
           %{
             status: "pending_approval",
             request_id: record.id,
             approval_url: approval_url,
             expires_in_minutes: 15,
             requested_ttl_minutes: record.requested_ttl_minutes,
             allowed_flags: record.allowed_flags,
             allowed_tools: record.allowed_tools,
             message:
               "Ask an admin to open approval_url in their browser and click Approve. Once approved, this MCP session is elevated automatically — no token needs to be pasted into chat."
           }}

        {:error, cs} ->
          {:error, format_changeset_error(cs)}
      end
    end
  end

  # --- :write ---

  defp run_tool(
         "set_override",
         %{
           "flag" => flag,
           "entity_type" => type,
           "entity_id" => id,
           "enabled" => enabled
         } = args,
         %{actor: actor}
       )
       when is_boolean(enabled) do
    opts =
      [note: Map.get(args, "note"), updated_by: actor, actor: actor]
      |> then(fn list ->
        if Map.has_key?(args, "payload"),
          do: Keyword.put(list, :payload, Map.get(args, "payload")),
          else: list
      end)

    case Greenlight.set_override(flag, type, id, enabled, opts) do
      {:ok, o} ->
        {:ok,
         %{
           flag: to_string(flag),
           entity_type: o.entity_type,
           entity_id: o.entity_id,
           enabled: o.enabled,
           payload: o.payload,
           note: o.note,
           updated_by: o.updated_by
         }}

      {:error, cs} ->
        {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool(
         "delete_override",
         %{"flag" => flag, "entity_type" => type, "entity_id" => id},
         %{actor: actor}
       ) do
    {:ok, count} = Greenlight.delete_override(flag, type, id, actor: actor)
    {:ok, %{flag: to_string(flag), entity_type: type, entity_id: to_string(id), deleted: count}}
  end

  defp run_tool(
         "add_segment_member",
         %{"segment" => seg, "entity_type" => type, "entity_id" => id},
         _ctx
       ) do
    case Greenlight.add_segment_member(seg, type, id) do
      {:ok, updated} -> {:ok, %{segment: updated.key, member_count: length(updated.members)}}
      {:error, :not_found} -> {:error, "Segment #{inspect(seg)} not found"}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool(
         "remove_segment_member",
         %{"segment" => seg, "entity_type" => type, "entity_id" => id},
         _ctx
       ) do
    case Greenlight.remove_segment_member(seg, type, id) do
      {:ok, updated} -> {:ok, %{segment: updated.key, member_count: length(updated.members)}}
      {:error, :not_found} -> {:error, "Segment #{inspect(seg)} not found"}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  # --- :admin ---

  defp run_tool("create_flag", %{"key" => key} = args, %{actor: actor}) do
    attrs = %{
      key: key,
      description: Map.get(args, "description", ""),
      enabled: false,
      payload: Map.get(args, "payload")
    }

    case Greenlight.create_flag(attrs, actor: actor) do
      {:ok, flag} ->
        {:ok,
         %{
           key: flag.key,
           description: flag.description,
           enabled: flag.enabled,
           payload: flag.payload
         }}

      {:error, cs} ->
        {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("set_global", %{"flag" => flag, "enabled" => enabled}, %{actor: actor})
       when is_boolean(enabled) do
    case Greenlight.set_global(flag, enabled, actor: actor) do
      {:ok, updated} -> {:ok, %{flag: updated.key, enabled: updated.enabled}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("set_payload", %{"flag" => flag} = args, %{actor: actor}) do
    payload_val = Map.get(args, "payload")

    case Greenlight.set_payload(flag, payload_val, actor: actor) do
      {:ok, updated} -> {:ok, %{flag: updated.key, payload: updated.payload}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("rollback_flag", %{"audit_log_id" => id}, %{actor: actor})
       when is_binary(id) do
    case Greenlight.rollback_flag(id, actor: actor) do
      {:ok, restored} ->
        {:ok,
         %{
           flag: restored.key,
           enabled: restored.enabled,
           rollout_percentage: restored.rollout_percentage,
           rollout_by: restored.rollout_by,
           payload: restored.payload,
           rolled_back_from_audit_id: id
         }}

      {:error, :not_found} ->
        {:error, "Audit log #{inspect(id)} not found"}

      {:error, :no_before_state} ->
        {:error, "Audit log #{inspect(id)} has no prior state to roll back to"}

      {:error, cs} ->
        {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("attach_segment", %{"flag" => flag, "segment" => seg}, %{actor: actor}) do
    case Greenlight.attach_segment(flag, seg, actor: actor) do
      {:ok, updated} -> {:ok, %{flag: updated.key, segment_keys: updated.segment_keys}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("detach_segment", %{"flag" => flag, "segment" => seg}, %{actor: actor}) do
    case Greenlight.detach_segment(flag, seg, actor: actor) do
      {:ok, updated} -> {:ok, %{flag: updated.key, segment_keys: updated.segment_keys}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool(
         "add_rule",
         %{"flag" => flag, "field" => field, "op" => op, "value" => value},
         %{actor: actor}
       ) do
    case Greenlight.add_rule(flag, %{field: field, op: op, value: value}, actor: actor) do
      {:ok, updated} -> {:ok, %{flag: updated.key, rules: updated.rules}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("set_rollout", %{"flag" => flag, "rollout_percentage" => pct} = args, %{
         actor: actor
       })
       when is_integer(pct) do
    attrs =
      %{rollout_percentage: pct}
      |> then(fn m ->
        case Map.get(args, "rollout_by") do
          by when is_binary(by) and by != "" -> Map.put(m, :rollout_by, by)
          _ -> m
        end
      end)

    case Greenlight.update_flag(flag, attrs, actor: actor) do
      {:ok, updated} ->
        {:ok,
         %{
           flag: updated.key,
           rollout_percentage: updated.rollout_percentage,
           rollout_by: updated.rollout_by
         }}

      {:error, cs} ->
        {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool(name, _args, _ctx) do
    {:error, "Invalid or missing arguments for tool #{name}"}
  end

  # ---------------------------------------------------------------------------
  # Tool Schemas
  # ---------------------------------------------------------------------------

  defp all_tools do
    entity_types = Greenlight.entities() |> Enum.map(& &1.type)
    entity_hint = if entity_types == [], do: "e.g. user, team", else: Enum.join(entity_types, ", ")

    [
      %{
        name: "list_flags",
        tier: :read,
        description:
          "List feature flags (filtered to lease scope if scoped) with status, counts, live eval stats, and health.",
        inputSchema: %{type: "object", properties: %{}, required: []}
      },
      %{
        name: "get_flag",
        tier: :read,
        description:
          "Get full details of a single feature flag including hydrated overrides, segments, targeting rules, and eval stats.",
        inputSchema: %{
          type: "object",
          properties: %{flag: %{type: "string", description: "Flag key (e.g. new_editor)"}},
          required: ["flag"]
        }
      },
      %{
        name: "evaluate_flag",
        tier: :read,
        description:
          "Dry-run evaluate a feature flag for a set of entity IDs and return both enabled boolean and the exact reason why.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string", description: "Flag key"},
            entities: %{
              type: "object",
              description: "Map of entity_type => entity_id (#{entity_hint})",
              additionalProperties: %{type: "string"}
            }
          },
          required: ["flag"]
        }
      },
      %{
        name: "search_entities",
        tier: :read,
        description:
          "Search configured entities (#{entity_hint}) by email, name, or ID so you can target overrides without knowing raw UUIDs.",
        inputSchema: %{
          type: "object",
          properties: %{
            entity_type: %{type: "string", description: "Entity type (#{entity_hint})"},
            query: %{type: "string", description: "Search substring or ID"},
            limit: %{type: "integer", description: "Max results (default 10, max 25)"}
          },
          required: ["entity_type"]
        }
      },
      %{
        name: "flags_for_entity",
        tier: :read,
        description:
          "Inspect every feature flag's effective status, reason, direct override, and related entities (e.g. a user's teams).",
        inputSchema: %{
          type: "object",
          properties: %{
            entity_type: %{type: "string", description: "Entity type (#{entity_hint})"},
            entity_id: %{type: "string", description: "Entity ID"}
          },
          required: ["entity_type", "entity_id"]
        }
      },
      %{
        name: "list_segments",
        tier: :read,
        description: "List all reusable audience segments, their members, rules, and attached flags.",
        inputSchema: %{type: "object", properties: %{}, required: []}
      },
      %{
        name: "audit_flags",
        tier: :read,
        description:
          "Scan lib/ AST for Greenlight flag references and report active, unregistered, and stale/unreferenced flags.",
        inputSchema: %{
          type: "object",
          properties: %{
            paths: %{
              type: "array",
              items: %{type: "string"},
              description: "Directories or files to scan (default [\"lib\"])"
            }
          },
          required: []
        }
      },
      %{
        name: "list_audit_logs",
        tier: :read,
        description:
          "List recent feature flag mutation history (who changed what, before/after diff, and audit_log_id for 1-click rollback).",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string", description: "Optional flag key to filter history"},
            limit: %{type: "integer", description: "Max entries (default 20, max 25)"}
          },
          required: []
        }
      },
      %{
        name: "request_elevation",
        tier: :read,
        description:
          "Request temporary, scoped write/admin elevation for this MCP session via an out-of-band admin browser approval link (zero secrets enter the LLM context).",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string", description: "Optional flag key to scope elevation (omit for all flags)"},
            access: %{type: "string", enum: ["write", "admin"], description: "Requested permission tier"},
            tools: %{
              type: "array",
              items: %{type: "string"},
              description: "Optional allowlist of mutating tools (e.g. [\"set_rollout\", \"rollback_flag\"])"
            },
            ttl_minutes: %{type: "integer", description: "Requested duration in minutes (default 60)"},
            label: %{type: "string", description: "Short label (e.g. Sentry Rollout Agent)"},
            reason: %{type: "string", description: "Why temporary access is needed (shown to approving admin)"}
          },
          required: ["access", "reason"]
        }
      },
      %{
        name: "set_override",
        tier: :write,
        description:
          "Set an explicit ON (true) or OFF (false) override on a flag for a specific entity, with optional JSON payload.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            entity_type: %{type: "string", description: "Entity type (#{entity_hint})"},
            entity_id: %{type: "string"},
            enabled: %{type: "boolean"},
            payload: %{description: "Optional JSON payload override (object, array, string, number, or null)"},
            note: %{type: "string", description: "Optional audit note"}
          },
          required: ["flag", "entity_type", "entity_id", "enabled"]
        }
      },
      %{
        name: "delete_override",
        tier: :write,
        description: "Remove a per-entity override so the entity falls back to normal flag rules.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            entity_type: %{type: "string"},
            entity_id: %{type: "string"}
          },
          required: ["flag", "entity_type", "entity_id"]
        }
      },
      %{
        name: "add_segment_member",
        tier: :write,
        description: "Add a specific entity to a reusable segment.",
        inputSchema: %{
          type: "object",
          properties: %{
            segment: %{type: "string"},
            entity_type: %{type: "string"},
            entity_id: %{type: "string"}
          },
          required: ["segment", "entity_type", "entity_id"]
        }
      },
      %{
        name: "remove_segment_member",
        tier: :write,
        description: "Remove a specific entity from a reusable segment.",
        inputSchema: %{
          type: "object",
          properties: %{
            segment: %{type: "string"},
            entity_type: %{type: "string"},
            entity_id: %{type: "string"}
          },
          required: ["segment", "entity_type", "entity_id"]
        }
      },
      %{
        name: "create_flag",
        tier: :admin,
        description: "Create a new feature flag (starts globally OFF).",
        inputSchema: %{
          type: "object",
          properties: %{
            key: %{type: "string"},
            description: %{type: "string"}
          },
          required: ["key"]
        }
      },
      %{
        name: "set_global",
        tier: :admin,
        description: "Enable or disable a feature flag globally for everyone.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            enabled: %{type: "boolean"}
          },
          required: ["flag", "enabled"]
        }
      },
      %{
        name: "set_payload",
        tier: :admin,
        description:
          "Set or clear the default JSON payload (e.g. model name, limits, config object) returned when a flag evaluates to true.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            payload: %{description: "Any JSON value (object, array, string, number, boolean) or null to clear"}
          },
          required: ["flag", "payload"]
        }
      },
      %{
        name: "rollback_flag",
        tier: :admin,
        description:
          "Atomically roll a feature flag (including rollout, rules, segments, payload, and overrides) back to the state before a specific audit_log_id.",
        inputSchema: %{
          type: "object",
          properties: %{
            audit_log_id: %{type: "string", description: "ID from list_audit_logs"}
          },
          required: ["audit_log_id"]
        }
      },
      %{
        name: "attach_segment",
        tier: :admin,
        description: "Attach a reusable segment to a feature flag.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            segment: %{type: "string"}
          },
          required: ["flag", "segment"]
        }
      },
      %{
        name: "detach_segment",
        tier: :admin,
        description: "Detach a reusable segment from a feature flag.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            segment: %{type: "string"}
          },
          required: ["flag", "segment"]
        }
      },
      %{
        name: "add_rule",
        tier: :admin,
        description: "Add a runtime attribute targeting rule to a feature flag.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            field: %{type: "string", description: "e.g. user.email or team.plan"},
            op: %{
              type: "string",
              enum: ["equals", "not_equals", "ends_with", "starts_with", "contains", "in"]
            },
            value: %{type: "string"}
          },
          required: ["flag", "field", "op", "value"]
        }
      },
      %{
        name: "set_rollout",
        tier: :admin,
        description: "Set deterministic percentage rollout (0-100) for a feature flag.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            rollout_percentage: %{type: "integer", minimum: 0, maximum: 100},
            rollout_by: %{type: "string", description: "Entity type for stickiness (#{entity_hint})"}
          },
          required: ["flag", "rollout_percentage"]
        }
      }
    ]
  end

  defp build_approval_url(conn, dashboard_path, request_id) do
    scheme = Atom.to_string(conn.scheme)

    port_suffix =
      case {scheme, conn.port} do
        {"http", 80} -> ""
        {"https", 443} -> ""
        {_, port} when is_integer(port) -> ":#{port}"
        _ -> ""
      end

    "#{scheme}://#{conn.host}#{port_suffix}#{dashboard_path}?approve=#{request_id}"
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp read_json_body(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn) do
    case Plug.Conn.read_body(conn, length: @max_body_bytes) do
      {:ok, raw, conn} ->
        case Jason.decode(raw) do
          {:ok, decoded} -> {:ok, decoded, conn}
          {:error, _} -> {:error, conn}
        end

      {:more, _partial, conn} ->
        {:error, :too_large, conn}

      _ ->
        {:error, conn}
    end
  end

  defp read_json_body(%Plug.Conn{body_params: params} = conn) when is_map(params) do
    {:ok, params, conn}
  end

  defp send_rpc_result(conn, id, result) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: id, result: result})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
    |> halt()
  end

  defp send_rpc_error(conn, id, code, message) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: id, error: %{code: code, message: message}})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
    |> halt()
  end

  defp normalize_permissions(perms) when is_list(perms) do
    perms
    |> Enum.map(fn
      p when p in [:read, :write, :admin] -> p
      :overrides -> :write
      "read" -> :read
      "write" -> :write
      "overrides" -> :write
      "admin" -> :admin
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp normalize_flag_list(flags) when is_list(flags) do
    flags
    |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp clamp_limit(n) when is_integer(n), do: max(1, min(25, n))
  defp clamp_limit(_), do: 10

  defp serialize_stats(stats) do
    %{
      total: stats.total,
      true_count: stats.true_count,
      false_count: stats.false_count,
      true_pct: stats.true_pct,
      last_evaluated_at:
        case stats.last_evaluated_at do
          %DateTime{} = dt -> DateTime.to_iso8601(dt)
          _ -> nil
        end
    }
  end

  defp emit_telemetry(tool, tier, actor, status) do
    if Code.ensure_loaded?(:telemetry) do
      :telemetry.execute(
        [:greenlight, :mcp_call],
        %{count: 1},
        %{tool: tool, tier: tier, actor: actor, status: status}
      )
    end

    :ok
  end

  defp format_changeset_error(%Ecto.Changeset{} = cs) do
    cs
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, errs} -> "#{field} #{Enum.join(errs, ", ")}" end)
  end

  defp format_changeset_error(other), do: inspect(other)
end
