defmodule Greenlight.Web.MCPPlug do
  @moduledoc """
  Zero-dependency Streamable HTTP MCP (Model Context Protocol, JSON-RPC 2.0)
  Plug for `Greenlight`, supporting both static bearer tokens and time-bounded,
  flag-scoped Agent Leases (`Greenlight.MCPToken`).

  ## Permission Tiers

    * `:read` (default) — Read-only inspection, evaluation debugging, entity search, and AST audit.
    * `:write` — Per-entity Allow/Deny overrides and segment membership changes.
    * `:admin` — Global toggles, creating flags, attaching segments, rules, and rollouts.

  Auth plugs can dynamically override per-request permissions, flag scope, and
  actor attribution via `conn.assigns`:

      conn
      |> Plug.Conn.assign(:greenlight_mcp_permissions, [:read, :write])
      |> Plug.Conn.assign(:greenlight_mcp_allowed_flags, ["new_editor"])
      |> Plug.Conn.assign(:greenlight_mcp_actor, "mcp:Rollout Agent")

  Callers connected with a permanent `:read`-only MCP connection can also pass a
  short-lived `"lease_token": "gl_lease_..."` inside any tool call's `arguments`
  for zero-reconnect, time-bounded elevation.
  """

  @behaviour Plug

  import Plug.Conn

  @default_protocol_version "2025-03-26"
  @supported_protocol_versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
  @server_name "greenlight"
  @server_version "0.1.0"

  @impl Plug
  def init(opts) do
    %{
      permissions: opts |> Keyword.get(:permissions, [:read]) |> normalize_permissions(),
      allowed_flags: opts |> Keyword.get(:allowed_flags, []) |> normalize_flag_list(),
      actor: Keyword.get(opts, :actor, "mcp")
    }
  end

  @impl Plug
  def call(%Plug.Conn{method: "POST"} = conn, opts) do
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

    actor =
      case conn.assigns[:greenlight_mcp_actor] do
        val when is_binary(val) and val != "" -> val
        _ -> opts.actor
      end

    ctx = %{permissions: permissions, allowed_flags: allowed_flags, actor: actor}

    case read_json_body(conn) do
      {:ok, %{"jsonrpc" => "2.0", "method" => method} = req, conn} ->
        handle_rpc(conn, method, Map.get(req, "params") || %{}, Map.get(req, "id"), ctx)

      {:ok, _other, conn} ->
        send_rpc_error(conn, nil, -32600, "Invalid Request: expected JSON-RPC 2.0 object")

      {:error, conn} ->
        send_rpc_error(conn, nil, -32700, "Parse error: invalid JSON body")
    end
  end

  def call(conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> put_resp_content_type("application/json")
    |> send_resp(405, Jason.encode!(%{error: "Method not allowed; use POST for MCP JSON-RPC"}))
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

  defp handle_rpc(conn, "initialize", params, id, _ctx) do
    requested = Map.get(params, "protocolVersion")

    negotiated =
      if requested in @supported_protocol_versions,
        do: requested,
        else: @default_protocol_version

    result = %{
      protocolVersion: negotiated,
      capabilities: %{tools: %{}},
      serverInfo: %{name: @server_name, version: @server_version}
    }

    send_rpc_result(conn, id, result)
  end

  defp handle_rpc(conn, "ping", _params, id, _ctx) do
    send_rpc_result(conn, id, %{})
  end

  defp handle_rpc(conn, "tools/list", _params, id, %{permissions: permissions}) do
    tools =
      all_tools()
      |> Enum.filter(&(&1.tier in permissions))
      |> Enum.map(&Map.take(&1, [:name, :description, :inputSchema]))

    send_rpc_result(conn, id, %{tools: tools})
  end

  defp handle_rpc(conn, "tools/call", %{"name" => name} = params, id, base_ctx) do
    raw_args = Map.get(params, "arguments") || %{}

    with {:ok, tool} <- find_tool(name),
         {:ok, ctx, args} <- maybe_apply_lease_token(base_ctx, raw_args),
         :ok <- check_permission(tool, ctx),
         :ok <- check_flag_scope(tool, args, ctx) do
      execute_and_respond(conn, id, tool, args, ctx)
    else
      {:error, :unknown_tool} ->
        send_rpc_error(conn, id, -32601, "Unknown tool: #{name}")

      {:error, :lease_invalid, reason} ->
        emit_telemetry(name, :lease, base_ctx.actor, :unauthorized)
        send_rpc_error(conn, id, -32001, "Invalid lease_token: #{reason}")

      {:error, :forbidden, tier} ->
        emit_telemetry(name, tier, base_ctx.actor, :forbidden)

        send_rpc_error(
          conn,
          id,
          -32001,
          "Permission denied: tool #{name} requires :#{tier} permission"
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

  defp maybe_apply_lease_token(_ctx, %{"lease_token" => raw_token} = args)
       when is_binary(raw_token) and raw_token != "" do
    clean_args = Map.delete(args, "lease_token")

    case Greenlight.verify_mcp_token(String.trim(raw_token)) do
      {:ok, lease} ->
        elevated_ctx = %{
          permissions: lease.permissions,
          allowed_flags: lease.allowed_flags,
          actor: lease.actor
        }

        {:ok, elevated_ctx, clean_args}

      {:error, reason} ->
        {:error, :lease_invalid, reason}
    end
  end

  defp maybe_apply_lease_token(ctx, args), do: {:ok, ctx, args}

  defp check_permission(%{tier: tier}, %{permissions: permissions}) do
    if tier in permissions, do: :ok, else: {:error, :forbidden, tier}
  end

  defp check_flag_scope(_tool, _args, %{allowed_flags: []}), do: :ok

  defp check_flag_scope(%{name: "create_flag"}, _args, %{allowed_flags: allowed}) do
    {:error, :out_of_scope,
     "Scope denied: lease is restricted to existing flags [#{Enum.join(allowed, ", ")}] and cannot create new flags"}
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

    {enabled?, reason} = Greenlight.evaluate(flag_key, opts)

    {:ok,
     %{
       flag: to_string(flag_key),
       enabled: enabled?,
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
                 reason: Greenlight.format_reason(r.reason),
                 direct_override:
                   case r.override do
                     nil -> nil
                     o -> %{enabled: o.enabled, note: o.note}
                   end
               }
             end)
         }}

      {:error, :not_found} ->
        {:error, "Entity #{type}:#{id} not found"}
    end
  end

  defp run_tool("list_segments", _args, _ctx) do
    segments =
      Greenlight.list_segments()
      |> Enum.map(fn s ->
        %{
          key: s.key,
          name: s.name,
          description: s.description,
          rules: s.rules,
          flag_keys: s.flag_keys,
          members:
            Enum.map(s.members, fn m ->
              %{entity_type: m.entity_type, entity_id: m.entity_id, label: m.entity.label}
            end)
        }
      end)

    {:ok, %{segments: segments}}
  end

  defp run_tool("audit_flags", args, _ctx) do
    paths =
      case Map.get(args, "paths") do
        list when is_list(list) and list != [] -> Enum.map(list, &to_string/1)
        _ -> ["lib"]
      end

    report = Greenlight.Audit.run(paths: paths, include_db: true)
    {:ok, Map.take(report, [:active, :unregistered, :stale])}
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
    note = Map.get(args, "note")

    case Greenlight.set_override(flag, type, id, enabled, note: note, updated_by: actor) do
      {:ok, o} ->
        {:ok,
         %{
           flag: to_string(flag),
           entity_type: o.entity_type,
           entity_id: o.entity_id,
           enabled: o.enabled,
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
         _ctx
       ) do
    {:ok, count} = Greenlight.delete_override(flag, type, id)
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

  defp run_tool("create_flag", %{"key" => key} = args, _ctx) do
    attrs = %{key: key, description: Map.get(args, "description", ""), enabled: false}

    case Greenlight.create_flag(attrs) do
      {:ok, flag} -> {:ok, %{key: flag.key, description: flag.description, enabled: flag.enabled}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("set_global", %{"flag" => flag, "enabled" => enabled}, _ctx)
       when is_boolean(enabled) do
    case Greenlight.set_global(flag, enabled) do
      {:ok, updated} -> {:ok, %{flag: updated.key, enabled: updated.enabled}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("attach_segment", %{"flag" => flag, "segment" => seg}, _ctx) do
    case Greenlight.attach_segment(flag, seg) do
      {:ok, updated} -> {:ok, %{flag: updated.key, segment_keys: updated.segment_keys}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("detach_segment", %{"flag" => flag, "segment" => seg}, _ctx) do
    case Greenlight.detach_segment(flag, seg) do
      {:ok, updated} -> {:ok, %{flag: updated.key, segment_keys: updated.segment_keys}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool(
         "add_rule",
         %{"flag" => flag, "field" => field, "op" => op, "value" => value},
         _ctx
       ) do
    case Greenlight.add_rule(flag, %{field: field, op: op, value: value}) do
      {:ok, updated} -> {:ok, %{flag: updated.key, rules: updated.rules}}
      {:error, cs} -> {:error, format_changeset_error(cs)}
    end
  end

  defp run_tool("set_rollout", %{"flag" => flag, "rollout_percentage" => pct} = args, _ctx)
       when is_integer(pct) do
    attrs =
      %{rollout_percentage: pct}
      |> then(fn m ->
        case Map.get(args, "rollout_by") do
          by when is_binary(by) and by != "" -> Map.put(m, :rollout_by, by)
          _ -> m
        end
      end)

    case Greenlight.update_flag(flag, attrs) do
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

    lease_prop = %{
      type: "string",
      description:
        "Optional time-bounded gl_lease_... token to elevate permissions for this call without reconnecting"
    }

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
        name: "set_override",
        tier: :write,
        description:
          "Set an explicit Allow (true) or Deny (false) override on a flag for a specific entity.",
        inputSchema: %{
          type: "object",
          properties: %{
            flag: %{type: "string"},
            entity_type: %{type: "string", description: "Entity type (#{entity_hint})"},
            entity_id: %{type: "string"},
            enabled: %{type: "boolean"},
            note: %{type: "string", description: "Optional audit note"},
            lease_token: lease_prop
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
            entity_id: %{type: "string"},
            lease_token: lease_prop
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
            entity_id: %{type: "string"},
            lease_token: lease_prop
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
            entity_id: %{type: "string"},
            lease_token: lease_prop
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
            description: %{type: "string"},
            lease_token: lease_prop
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
            enabled: %{type: "boolean"},
            lease_token: lease_prop
          },
          required: ["flag", "enabled"]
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
            segment: %{type: "string"},
            lease_token: lease_prop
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
            segment: %{type: "string"},
            lease_token: lease_prop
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
            value: %{type: "string"},
            lease_token: lease_prop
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
            rollout_by: %{type: "string", description: "Entity type for stickiness (#{entity_hint})"},
            lease_token: lease_prop
          },
          required: ["flag", "rollout_percentage"]
        }
      }
    ]
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp read_json_body(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn) do
    case Plug.Conn.read_body(conn) do
      {:ok, raw, conn} ->
        case Jason.decode(raw) do
          {:ok, decoded} -> {:ok, decoded, conn}
          {:error, _} -> {:error, conn}
        end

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
