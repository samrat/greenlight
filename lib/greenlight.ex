defmodule Greenlight do
  @moduledoc """
  Self-hosted feature flags for Elixir & Phoenix backed by your existing Ecto
  database + ETS cache, with automatic Ecto schema discovery, reusable segments,
  runtime targeting rules, live evaluation telemetry, `async: true` process
  test overrides, and a standalone LiveView dashboard.

  ## Evaluation Precedence

  1. Process-scoped test override (`put_test_override/2`)
  2. Explicit entity overrides, in configured `entities:` order (first = highest precedence)
  3. Global `enabled` toggle
  4. Attached Segments (hand-picked members or segment rules)
  5. Flag-level runtime attribute targeting rules
  6. Deterministic percentage rollout sticky by configured `rollout_by` entity
  7. Registered flag default (or `false`)
  """

  import Ecto.Query, warn: false

  alias Greenlight.{Cache, Config, Entity, Flag, MCPToken, Override, Segment, Stats}

  @test_override_dict_key :greenlight_test_overrides

  def child_spec(opts) do
    Cache.child_spec(opts)
  end

  # ---------------------------------------------------------------------------
  # Registry, Stats & Config Accessors
  # ---------------------------------------------------------------------------

  def known_flags, do: Config.known_flags()
  def known_flag?(flag), do: Map.has_key?(Config.known_flags_by_key(), normalize_key(flag))
  def entities, do: Config.entities()
  def rule_field_options, do: Entity.rule_field_options()
  def topic, do: Config.topic()
  def pubsub, do: Config.pubsub()

  def stats(flag), do: Stats.get(normalize_key(flag))
  def all_stats, do: Stats.all_local_deltas()
  def flush_stats, do: Stats.flush()

  def reset_stats(:all) do
    Stats.reset(:all)
    broadcast_change(:all)
    :ok
  end

  def reset_stats(flag) do
    key = normalize_key(flag)
    Stats.reset(key)
    broadcast_change(key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Evaluation API
  # ---------------------------------------------------------------------------

  def enabled?(flag, opts \\ []) do
    {result, _reason} = evaluate(flag, opts)
    result
  end

  @doc """
  Evaluates `flag` for the given context and returns `{boolean, reason}`.

  Pass `track: false` inside `opts` (keyword list) to evaluate without
  incrementing live telemetry counters (used by the dashboard simulator).
  """
  def evaluate(flag, opts \\ []) do
    flag_key = normalize_key(flag)
    {track?, eval_opts} = extract_track_opt(opts)

    {result, reason} =
      case get_test_override(flag_key) do
        {:ok, value} ->
          {value, :test_override}

        :none ->
          ctx = normalize_context(eval_opts)
          snapshot = load_cached_snapshot(flag_key)
          evaluate_snapshot(flag_key, snapshot, ctx)
      end

    if track? do
      Stats.record(flag_key, result, reason)
    end

    {result, reason}
  end

  # ---------------------------------------------------------------------------
  # Test Helpers (async-safe process overrides)
  # ---------------------------------------------------------------------------

  def put_test_override(flag, enabled) when is_boolean(enabled) do
    overrides =
      Process.get(@test_override_dict_key, %{})
      |> Map.put(normalize_key(flag), enabled)

    Process.put(@test_override_dict_key, overrides)
    :ok
  end

  def clear_test_overrides do
    Process.delete(@test_override_dict_key)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Flag Mutation API
  # ---------------------------------------------------------------------------

  def enable(flag, opts \\ []) do
    case extract_override_target(opts) do
      nil -> set_global(flag, true)
      {entity_type, entity_id} -> set_override(flag, entity_type, entity_id, true, opts)
    end
  end

  def disable(flag, opts \\ []) do
    case extract_override_target(opts) do
      nil -> set_global(flag, false)
      {entity_type, entity_id} -> set_override(flag, entity_type, entity_id, false, opts)
    end
  end

  def set_global(flag, enabled) when is_boolean(enabled) do
    with {:ok, record} <- ensure_flag(flag) do
      update_flag(record, %{enabled: enabled})
    end
  end

  def create_flag(attrs) when is_map(attrs) do
    %Flag{}
    |> Flag.changeset(attrs)
    |> Config.repo().insert()
    |> tap_broadcast()
  end

  def update_flag(%Flag{} = flag, attrs) when is_map(attrs) do
    flag
    |> Flag.changeset(attrs)
    |> Config.repo().update()
    |> tap_broadcast()
  end

  def update_flag(flag_key, attrs)
      when (is_binary(flag_key) or is_atom(flag_key)) and is_map(attrs) do
    with {:ok, record} <- ensure_flag(flag_key) do
      update_flag(record, attrs)
    end
  end

  def delete_flag(%Flag{} = flag) do
    flag
    |> Config.repo().delete()
    |> tap_broadcast()
  end

  def delete_flag(flag_key) when is_binary(flag_key) or is_atom(flag_key) do
    key = normalize_key(flag_key)

    case Config.repo().get_by(Flag, key: key) do
      nil -> {:error, :not_found}
      %Flag{} = record -> delete_flag(record)
    end
  end

  def set_override(flag, entity_type, entity_id, enabled, opts \\ []) when is_boolean(enabled) do
    entity_type_str = normalize_key(entity_type)
    entity_id_str = to_string(entity_id)

    with {:ok, record} <- ensure_flag(flag) do
      attrs = %{
        flag_id: record.id,
        entity_type: entity_type_str,
        entity_id: entity_id_str,
        enabled: enabled,
        note: Keyword.get(opts, :note),
        updated_by: Keyword.get(opts, :updated_by)
      }

      changeset = Override.changeset(%Override{}, attrs)

      Config.repo().insert(
        changeset,
        on_conflict: {:replace, [:enabled, :note, :updated_by, :updated_at]},
        conflict_target: [:flag_id, :entity_type, :entity_id],
        returning: true
      )
      |> case do
        {:ok, override} ->
          broadcast_change(record.key)
          {:ok, override}

        {:error, cs} ->
          {:error, cs}
      end
    end
  end

  def delete_override(flag, entity_type, entity_id) do
    key = normalize_key(flag)
    entity_type_str = normalize_key(entity_type)
    entity_id_str = to_string(entity_id)

    case Config.repo().get_by(Flag, key: key) do
      nil ->
        {:ok, 0}

      %Flag{id: flag_id} ->
        {count, _} =
          from(o in Override,
            where:
              o.flag_id == ^flag_id and
                o.entity_type == ^entity_type_str and
                o.entity_id == ^entity_id_str
          )
          |> Config.repo().delete_all()

        broadcast_change(key)
        {:ok, count}
    end
  end

  def add_rule(flag, rule_attrs) when is_map(rule_attrs) do
    with {:ok, record} <- ensure_flag(flag) do
      new_rule = %{
        "id" => Ecto.UUID.generate(),
        "field" => to_string(Map.get(rule_attrs, "field") || Map.get(rule_attrs, :field) || ""),
        "op" => to_string(Map.get(rule_attrs, "op") || Map.get(rule_attrs, :op) || ""),
        "value" => to_string(Map.get(rule_attrs, "value") || Map.get(rule_attrs, :value) || "")
      }

      update_flag(record, %{rules: (record.rules || []) ++ [new_rule]})
    end
  end

  def remove_rule(flag, rule_id) when is_binary(rule_id) do
    with {:ok, record} <- ensure_flag(flag) do
      remaining = Enum.reject(record.rules || [], &(Map.get(&1, "id") == rule_id))
      update_flag(record, %{rules: remaining})
    end
  end

  @doc """
  Attaches a reusable segment (by key) to `flag`.
  """
  def attach_segment(flag, segment_key) do
    seg_key = normalize_key(segment_key)

    with {:ok, record} <- ensure_flag(flag) do
      next_keys = Enum.uniq((record.segment_keys || []) ++ [seg_key])
      update_flag(record, %{segment_keys: next_keys})
    end
  end

  @doc """
  Detaches a reusable segment (by key) from `flag`.
  """
  def detach_segment(flag, segment_key) do
    seg_key = normalize_key(segment_key)

    with {:ok, record} <- ensure_flag(flag) do
      next_keys = Enum.reject(record.segment_keys || [], &(&1 == seg_key))
      update_flag(record, %{segment_keys: next_keys})
    end
  end

  def ensure_flag(flag) do
    key = normalize_key(flag)
    repo = Config.repo()

    case repo.get_by(Flag, key: key) do
      %Flag{} = existing ->
        {:ok, existing}

      nil ->
        meta = Map.get(Config.known_flags_by_key(), key, %{description: "", default: false})

        %Flag{}
        |> Flag.changeset(%{
          key: key,
          description: meta.description,
          enabled: meta.default,
          rollout_by: Config.default_rollout_by()
        })
        |> repo.insert(on_conflict: :nothing, conflict_target: :key)
        |> case do
          {:ok, %Flag{id: id} = inserted} when not is_nil(id) ->
            broadcast_change(key)
            {:ok, inserted}

          {:ok, _} ->
            case repo.get_by(Flag, key: key) do
              %Flag{} = existing -> {:ok, existing}
              nil -> {:error, :not_found}
            end

          {:error, cs} ->
            {:error, cs}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Segments API
  # ---------------------------------------------------------------------------

  def list_segments do
    segments =
      from(s in Segment, order_by: [asc: s.key])
      |> Config.repo().all()

    flags_by_segment =
      from(f in Flag, select: {f.key, f.segment_keys})
      |> Config.repo().all()
      |> Enum.reduce(%{}, fn {flag_key, seg_keys}, acc ->
        Enum.reduce(seg_keys || [], acc, fn sk, inner ->
          Map.update(inner, sk, [flag_key], &[flag_key | &1])
        end)
      end)

    hydrate_segments(segments, flags_by_segment)
  end

  def get_segment(segment_key) do
    key = normalize_key(segment_key)

    case Config.repo().get_by(Segment, key: key) do
      nil ->
        nil

      %Segment{} = seg ->
        attached_flags =
          from(f in Flag, where: ^key in f.segment_keys, select: f.key, order_by: [asc: f.key])
          |> Config.repo().all()

        [hydrated] = hydrate_segments([seg], %{key => attached_flags})
        hydrated
    end
  end

  def create_segment(attrs) when is_map(attrs) do
    %Segment{}
    |> Segment.changeset(attrs)
    |> Config.repo().insert()
    |> tap_segment_broadcast()
  end

  def update_segment(%Segment{} = segment, attrs) when is_map(attrs) do
    segment
    |> Segment.changeset(attrs)
    |> Config.repo().update()
    |> tap_segment_broadcast()
  end

  def update_segment(segment_key, attrs)
      when (is_binary(segment_key) or is_atom(segment_key)) and is_map(attrs) do
    case Config.repo().get_by(Segment, key: normalize_key(segment_key)) do
      nil -> {:error, :not_found}
      %Segment{} = seg -> update_segment(seg, attrs)
    end
  end

  def delete_segment(%Segment{key: key} = segment) do
    repo = Config.repo()

    # Detach from any flags referencing this segment
    from(f in Flag, where: ^key in f.segment_keys)
    |> repo.all()
    |> Enum.each(fn flag ->
      next_keys = Enum.reject(flag.segment_keys || [], &(&1 == key))

      flag
      |> Flag.changeset(%{segment_keys: next_keys})
      |> repo.update()
      |> tap_broadcast()
    end)

    segment
    |> repo.delete()
    |> tap_segment_broadcast()
  end

  def delete_segment(segment_key) when is_binary(segment_key) or is_atom(segment_key) do
    case Config.repo().get_by(Segment, key: normalize_key(segment_key)) do
      nil -> {:error, :not_found}
      %Segment{} = seg -> delete_segment(seg)
    end
  end

  def add_segment_member(segment_key, entity_type, entity_id) do
    case Config.repo().get_by(Segment, key: normalize_key(segment_key)) do
      nil ->
        {:error, :not_found}

      %Segment{} = seg ->
        entry = %{
          "entity_type" => normalize_key(entity_type),
          "entity_id" => to_string(entity_id)
        }

        update_segment(seg, %{members: (seg.members || []) ++ [entry]})
    end
  end

  def remove_segment_member(segment_key, entity_type, entity_id) do
    case Config.repo().get_by(Segment, key: normalize_key(segment_key)) do
      nil ->
        {:error, :not_found}

      %Segment{} = seg ->
        type_str = normalize_key(entity_type)
        id_str = to_string(entity_id)

        remaining =
          Enum.reject(seg.members || [], fn m ->
            m["entity_type"] == type_str and m["entity_id"] == id_str
          end)

        update_segment(seg, %{members: remaining})
    end
  end

  def add_segment_rule(segment_key, rule_attrs) when is_map(rule_attrs) do
    case Config.repo().get_by(Segment, key: normalize_key(segment_key)) do
      nil ->
        {:error, :not_found}

      %Segment{} = seg ->
        new_rule = %{
          "id" => Ecto.UUID.generate(),
          "field" => to_string(Map.get(rule_attrs, "field") || Map.get(rule_attrs, :field) || ""),
          "op" => to_string(Map.get(rule_attrs, "op") || Map.get(rule_attrs, :op) || ""),
          "value" => to_string(Map.get(rule_attrs, "value") || Map.get(rule_attrs, :value) || "")
        }

        update_segment(seg, %{rules: (seg.rules || []) ++ [new_rule]})
    end
  end

  def remove_segment_rule(segment_key, rule_id) when is_binary(rule_id) do
    case Config.repo().get_by(Segment, key: normalize_key(segment_key)) do
      nil ->
        {:error, :not_found}

      %Segment{} = seg ->
        remaining = Enum.reject(seg.rules || [], &(Map.get(&1, "id") == rule_id))
        update_segment(seg, %{rules: remaining})
    end
  end

  # ---------------------------------------------------------------------------
  # Scoped, Time-Bounded MCP Agent Leases
  # ---------------------------------------------------------------------------

  @doc """
  Creates a time-bounded, flag-scoped MCP agent lease token.

  Returns `{:ok, %Greenlight.MCPToken{}, raw_token}` — `raw_token` (`"gl_lease_..."`)
  is only returned once; only its SHA-256 hash is stored in Postgres.

  ## Attributes

    * `:label` - Human name for the lease (e.g. `"Sentry Rollout Agent"`)
    * `:permissions` - List from `[:read, :write, :admin]` (default `[:read, :write]`)
    * `:allowed_flags` - Optional list of flag keys (default `[]` = all flags)
    * `:ttl_minutes` - Lease duration in minutes (default `60`, max `43_200` = 30 days)
    * `:expires_at` - Explicit `%DateTime{}` override instead of `:ttl_minutes`
    * `:created_by` - Optional admin attribution (e.g. email)
  """
  def create_mcp_token(attrs) when is_map(attrs) do
    raw_token = "gl_lease_" <> Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    token_prefix = String.slice(raw_token, 0, 14)
    token_hash = hash_mcp_token(raw_token)

    expires_at =
      case Map.get(attrs, :expires_at) || Map.get(attrs, "expires_at") do
        %DateTime{} = dt ->
          DateTime.truncate(dt, :second)

        _ ->
          ttl =
            (Map.get(attrs, :ttl_minutes) || Map.get(attrs, "ttl_minutes") || 60)
            |> parse_ttl_minutes()

          DateTime.utc_now() |> DateTime.add(ttl * 60, :second) |> DateTime.truncate(:second)
      end

    token_attrs = %{
      label: Map.get(attrs, :label) || Map.get(attrs, "label") || "Agent Lease",
      token_prefix: token_prefix,
      token_hash: token_hash,
      permissions:
        Map.get(attrs, :permissions) || Map.get(attrs, "permissions") || ["read", "write"],
      allowed_flags: Map.get(attrs, :allowed_flags) || Map.get(attrs, "allowed_flags") || [],
      expires_at: expires_at,
      created_by: Map.get(attrs, :created_by) || Map.get(attrs, "created_by")
    }

    %MCPToken{}
    |> MCPToken.changeset(token_attrs)
    |> Config.repo().insert()
    |> case do
      {:ok, record} ->
        broadcast_change(:mcp_tokens)
        {:ok, record, raw_token}

      {:error, cs} ->
        {:error, cs}
    end
  end

  @doc """
  Verifies a raw `"gl_lease_..."` token, checking revocation and expiration.
  Updates `last_used_at` (throttled to 30s) and returns `{:ok, lease_info}`.
  """
  def verify_mcp_token("gl_lease_" <> _ = raw_token) do
    hash = hash_mcp_token(raw_token)
    repo = Config.repo()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    case repo.get_by(MCPToken, token_hash: hash) do
      nil ->
        {:error, :invalid}

      %MCPToken{revoked_at: revoked_at} when not is_nil(revoked_at) ->
        {:error, :revoked}

      %MCPToken{expires_at: expires_at} = token ->
        if DateTime.compare(now, expires_at) == :lt do
          maybe_touch_mcp_token(repo, token, now)

          perms =
            Enum.map(token.permissions || ["read"], fn
              "write" -> :write
              "overrides" -> :write
              "admin" -> :admin
              _ -> :read
            end)
            |> Enum.uniq()

          actor =
            case token.created_by do
              by when is_binary(by) and by != "" -> "mcp:#{token.label} (#{by})"
              _ -> "mcp:#{token.label}"
            end

          {:ok,
           %{
             id: token.id,
             label: token.label,
             permissions: perms,
             allowed_flags: token.allowed_flags || [],
             actor: actor,
             expires_at: token.expires_at
           }}
        else
          {:error, :expired}
        end
    end
  end

  def verify_mcp_token(_), do: {:error, :invalid}

  def list_mcp_tokens do
    now = DateTime.utc_now()

    from(t in MCPToken, order_by: [desc: t.inserted_at], limit: 50)
    |> Config.repo().all()
    |> Enum.map(fn t ->
      %{
        id: t.id,
        label: t.label,
        token_prefix: t.token_prefix,
        permissions: t.permissions || ["read"],
        allowed_flags: t.allowed_flags || [],
        expires_at: t.expires_at,
        revoked_at: t.revoked_at,
        last_used_at: t.last_used_at,
        created_by: t.created_by,
        inserted_at: t.inserted_at,
        status: MCPToken.status(t, now)
      }
    end)
  end

  def revoke_mcp_token(id) when is_binary(id) do
    repo = Config.repo()

    case repo.get(MCPToken, id) do
      nil ->
        {:error, :not_found}

      %MCPToken{} = token ->
        now = DateTime.utc_now() |> DateTime.truncate(:second)

        token
        |> MCPToken.changeset(%{revoked_at: now})
        |> repo.update()
        |> case do
          {:ok, updated} ->
            broadcast_change(:mcp_tokens)
            {:ok, updated}

          {:error, cs} ->
            {:error, cs}
        end
    end
  end

  def delete_mcp_token(id) when is_binary(id) do
    repo = Config.repo()

    case repo.get(MCPToken, id) do
      nil ->
        {:error, :not_found}

      %MCPToken{} = token ->
        case repo.delete(token) do
          {:ok, deleted} ->
            broadcast_change(:mcp_tokens)
            {:ok, deleted}

          {:error, cs} ->
            {:error, cs}
        end
    end
  end

  defp hash_mcp_token(raw_token) do
    :crypto.hash(:sha256, raw_token) |> Base.encode16(case: :lower)
  end

  defp maybe_touch_mcp_token(repo, %MCPToken{id: id, last_used_at: last_used_at}, now) do
    should_touch? =
      is_nil(last_used_at) or DateTime.diff(now, last_used_at, :second) >= 30

    if should_touch? do
      from(t in MCPToken, where: t.id == ^id)
      |> repo.update_all(set: [last_used_at: now])
    end

    :ok
  end

  defp parse_ttl_minutes(n) when is_integer(n), do: max(1, min(43_200, n))

  defp parse_ttl_minutes(s) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {n, _} -> max(1, min(43_200, n))
      :error -> 60
    end
  end

  defp parse_ttl_minutes(_), do: 60

  # ---------------------------------------------------------------------------
  # Dashboard Queries
  # ---------------------------------------------------------------------------

  def list_flags do
    db_flags =
      from(f in Flag,
        order_by: [asc: f.key],
        preload: [overrides: ^from(o in Override, order_by: [desc: o.updated_at])]
      )
      |> Config.repo().all()

    db_by_key = Map.new(db_flags, &{&1.key, &1})

    virtual_flags =
      Config.known_flags()
      |> Enum.reject(&Map.has_key?(db_by_key, &1.key))
      |> Enum.map(fn meta ->
        %Flag{
          id: nil,
          key: meta.key,
          description: meta.description,
          enabled: meta.default,
          rollout_percentage: 0,
          rollout_by: Config.default_rollout_by(),
          rules: [],
          segment_keys: [],
          overrides: []
        }
      end)

    all_flags = Enum.sort_by(db_flags ++ virtual_flags, & &1.key)
    hydrate_flags(all_flags)
  end

  def get_flag(flag_key) do
    key = normalize_key(flag_key)

    case from(f in Flag,
           where: f.key == ^key,
           preload: [overrides: ^from(o in Override, order_by: [desc: o.updated_at])]
         )
         |> Config.repo().one() do
      %Flag{} = record ->
        [hydrated] = hydrate_flags([record])
        hydrated

      nil ->
        case Map.get(Config.known_flags_by_key(), key) do
          nil ->
            nil

          meta ->
            [hydrated] =
              hydrate_flags([
                %Flag{
                  id: nil,
                  key: meta.key,
                  description: meta.description,
                  enabled: meta.default,
                  rollout_percentage: 0,
                  rollout_by: Config.default_rollout_by(),
                  rules: [],
                  segment_keys: [],
                  overrides: []
                }
              ])

            hydrated
        end
    end
  end

  def flags_for_entity(entity_type, entity_id) do
    type = normalize_key(entity_type)
    id_str = to_string(entity_id)

    case Entity.fetch_one(type, id_str) do
      nil ->
        {:error, :not_found}

      record ->
        related_opts = Entity.related_context(type, record)

        eval_ctx =
          merge_context(
            normalize_context(related_opts),
            %{ids: %{type => id_str}, records: %{type => record}}
          )

        flags =
          list_flags()
          |> Enum.map(fn flag ->
            override =
              Enum.find(flag.overrides, fn o ->
                o.entity_type == type and o.entity_id == id_str
              end)

            {effective_enabled, reason} = evaluate(flag.key, Keyword.put([ctx: eval_ctx], :track, false))

            %{
              flag: flag,
              override: override,
              effective_enabled: effective_enabled,
              reason: reason
            }
          end)

        related_entities = Entity.related_entities(type, record)

        {:ok,
         %{
           entity: Entity.summarize(type, record),
           related_entities: related_entities,
           flags: flags
         }}
    end
  end

  def search_entities(entity_type, query \\ "", limit \\ 10) do
    Entity.search(entity_type, query, limit)
  end

  def search_all_entities(query \\ "", limit \\ 12) do
    Entity.search_all(query, limit)
  end

  def format_reason(:test_override), do: "Test override"

  def format_reason({:override, entity_type}) do
    label =
      case Config.entity_by_type(entity_type) do
        %{singular: singular} -> singular
        nil -> String.capitalize(to_string(entity_type))
      end

    "#{label} override"
  end

  def format_reason(:global), do: "Global ON"
  def format_reason({:segment, seg_key}), do: "Segment @#{seg_key}"

  def format_reason({:rule, %{"field" => f, "op" => op, "value" => v}}),
    do: "Rule: #{f} #{op} #{v}"

  def format_reason({:rollout, pct, by}), do: "#{pct}% #{by} rollout"
  def format_reason(:default), do: "Default"
  def format_reason(other), do: inspect(other)

  # ---------------------------------------------------------------------------
  # Private Evaluation Helpers
  # ---------------------------------------------------------------------------

  defp load_cached_snapshot(flag_key) do
    Cache.fetch(flag_key, fn ->
      case from(f in Flag, where: f.key == ^flag_key, preload: [:overrides])
           |> Config.repo().one() do
        nil ->
          :not_found

        %Flag{} = flag ->
          overrides =
            Map.new(flag.overrides, fn o ->
              {{o.entity_type, o.entity_id}, o.enabled}
            end)

          rollout_by =
            if flag.rollout_by in [nil, ""], do: Config.default_rollout_by(), else: flag.rollout_by

          %{
            key: flag.key,
            enabled: flag.enabled,
            rollout_percentage: flag.rollout_percentage,
            rollout_by: rollout_by,
            rules: flag.rules || [],
            segment_keys: flag.segment_keys || [],
            overrides: overrides
          }
      end
    end)
  end

  defp load_cached_segment(segment_key) do
    Cache.fetch({:segment, segment_key}, fn ->
      case Config.repo().get_by(Segment, key: segment_key) do
        nil ->
          :not_found

        %Segment{} = seg ->
          member_set =
            MapSet.new(seg.members || [], fn m ->
              {m["entity_type"], m["entity_id"]}
            end)

          %{
            key: seg.key,
            rules: seg.rules || [],
            member_set: member_set
          }
      end
    end)
  end

  defp evaluate_snapshot(flag_key, :not_found, _ctx) do
    default =
      case Map.get(Config.known_flags_by_key(), flag_key) do
        %{default: val} -> val
        _ -> false
      end

    {default, :default}
  end

  defp evaluate_snapshot(flag_key, snapshot, ctx) do
    case match_override(snapshot.overrides, ctx) do
      {:ok, entity_type, val} ->
        {val, {:override, entity_type}}

      :none ->
        if snapshot.enabled do
          {true, :global}
        else
          evaluate_targeting(flag_key, snapshot, ctx)
        end
    end
  end

  defp evaluate_targeting(flag_key, snapshot, ctx) do
    case match_segments(snapshot.segment_keys, ctx) do
      {:matched, seg_key} ->
        {true, {:segment, seg_key}}

      :no_match ->
        case match_rules(snapshot.rules, ctx) do
          {:matched, rule} ->
            {true, {:rule, rule}}

          :no_match ->
            evaluate_rollout(flag_key, snapshot, ctx)
        end
    end
  end

  defp match_segments([], _ctx), do: :no_match

  defp match_segments(segment_keys, ctx) when is_list(segment_keys) do
    Enum.find_value(segment_keys, :no_match, fn seg_key ->
      case load_cached_segment(seg_key) do
        :not_found ->
          nil

        segment ->
          if segment_matches?(segment, ctx), do: {:matched, seg_key}, else: nil
      end
    end)
  end

  defp segment_matches?(%{member_set: member_set, rules: rules}, ctx) do
    member_match? =
      Enum.any?(ctx.ids, fn {type, id} ->
        MapSet.member?(member_set, {type, id})
      end)

    member_match? or match_rules(rules, ctx) != :no_match
  end

  defp match_override(overrides, %{ids: ids}) when map_size(ids) == 0 or map_size(overrides) == 0,
    do: :none

  defp match_override(overrides, %{ids: ids}) do
    configured_order = Config.entity_types()
    extra_types = Map.keys(ids) -- configured_order

    Enum.find_value(configured_order ++ extra_types, :none, fn type ->
      with {:ok, id} <- Map.fetch(ids, type),
           {:ok, val} <- Map.fetch(overrides, {type, id}) do
        {:ok, type, val}
      else
        _ -> nil
      end
    end)
  end

  defp evaluate_rollout(flag_key, %{rollout_percentage: pct, rollout_by: by}, %{ids: ids})
       when is_integer(pct) and pct > 0 do
    bucket_id =
      Map.get(ids, by) ||
        Enum.find_value(Config.entity_types(), fn t -> Map.get(ids, t) end) ||
        ids |> Map.values() |> List.first()

    cond do
      pct >= 100 ->
        {true, {:rollout, 100, by}}

      is_binary(bucket_id) and :erlang.phash2({flag_key, bucket_id}, 100) < pct ->
        {true, {:rollout, pct, by}}

      true ->
        {false, :default}
    end
  end

  defp evaluate_rollout(_flag_key, _snapshot, _ctx), do: {false, :default}

  defp match_rules([], _ctx), do: :no_match

  defp match_rules(rules, ctx) when is_list(rules) do
    ctx = ensure_rule_entities_loaded(rules, ctx)

    Enum.find_value(rules, :no_match, fn rule ->
      if rule_matches?(rule, ctx), do: {:matched, rule}, else: nil
    end)
  end

  defp ensure_rule_entities_loaded(rules, ctx) do
    needed_types =
      rules
      |> Enum.map(fn rule ->
        case String.split(Map.get(rule, "field", ""), ".", parts: 2) do
          [type, _attr] -> type
          _ -> nil
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    Enum.reduce(needed_types, ctx, fn type, acc ->
      if is_nil(Map.get(acc.records, type)) and is_binary(Map.get(acc.ids, type)) do
        case Entity.fetch_one(type, acc.ids[type]) do
          nil -> acc
          record -> put_in(acc, [:records, type], record)
        end
      else
        acc
      end
    end)
  end

  defp rule_matches?(%{"field" => field, "op" => op, "value" => target}, ctx) do
    with [entity_type, attr_name] <- String.split(field, ".", parts: 2),
         record when not is_nil(record) <- Map.get(ctx.records, entity_type),
         {:ok, actual} <- Entity.extract_attribute(entity_type, attr_name, record) do
      compare_value(actual, op, target)
    else
      _ -> false
    end
  end

  defp rule_matches?(_, _), do: false

  defp compare_value(actual, op, target) do
    a = actual |> String.trim() |> String.downcase()
    t = target |> String.trim() |> String.downcase()

    case op do
      "equals" -> a == t
      "not_equals" -> a != t
      "ends_with" -> t != "" and String.ends_with?(a, t)
      "starts_with" -> t != "" and String.starts_with?(a, t)
      "contains" -> t != "" and String.contains?(a, t)
      "in" -> compare_in(a, t)
      _ -> false
    end
  end

  defp compare_in(actual, target) do
    target
    |> String.split(~r/[,]+/)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.member?(actual)
  end

  # ---------------------------------------------------------------------------
  # Context Normalization
  # ---------------------------------------------------------------------------

  defp extract_track_opt(opts) when is_list(opts) do
    {track?, rest} =
      case List.keytake(opts, :track, 0) do
        {{:track, val}, remaining} when is_boolean(val) -> {val, remaining}
        _ -> {true, opts}
      end

    case List.keyfind(rest, :ctx, 0) do
      {:ctx, %{ids: _, records: _} = prebuilt} -> {track?, prebuilt}
      _ -> {track?, rest}
    end
  end

  defp extract_track_opt(other), do: {true, other}

  defp normalize_context(%{ids: ids, records: records}) when is_map(ids) and is_map(records),
    do: %{ids: ids, records: records}

  defp normalize_context(%{__struct__: _} = record) do
    put_context_struct(%{ids: %{}, records: %{}}, record)
  end

  defp normalize_context(list) when is_list(list) do
    Enum.reduce(list, %{ids: %{}, records: %{}}, fn item, acc ->
      case item do
        %{__struct__: _} = record ->
          put_context_struct(acc, record)

        {k, v} when k in [:for, :for_actor] ->
          put_context_struct(acc, v)

        {k, v} ->
          put_context_kv(acc, k, v)

        _ ->
          acc
      end
    end)
  end

  defp normalize_context(map) when is_map(map) do
    map |> Enum.to_list() |> normalize_context()
  end

  defp normalize_context(_), do: %{ids: %{}, records: %{}}

  defp put_context_struct(ctx, %{__struct__: _} = record) do
    case Entity.resolve_struct(record) do
      {:ok, type, id, rec} ->
        ctx
        |> put_in([:ids, type], id)
        |> put_in([:records, type], rec)

      :error ->
        ctx
    end
  end

  defp put_context_struct(ctx, _), do: ctx

  defp put_context_kv(ctx, _k, nil), do: ctx
  defp put_context_kv(ctx, _k, ""), do: ctx

  defp put_context_kv(ctx, key, %{__struct__: _} = record) do
    type = normalize_key(key)

    case Entity.resolve_struct(record) do
      {:ok, resolved_type, id, rec} ->
        ctx
        |> put_in([:ids, resolved_type], id)
        |> put_in([:records, resolved_type], rec)

      :error ->
        id = Entity.record_id(type, record)

        ctx
        |> put_in([:ids, type], id)
        |> put_in([:records, type], record)
    end
  end

  defp put_context_kv(ctx, key, val) do
    key_str = normalize_key(key)

    cond do
      String.ends_with?(key_str, "_id") ->
        type = String.replace_suffix(key_str, "_id", "")
        id_str = to_string(val)

        if id_str == "" or Map.has_key?(ctx.ids, type) do
          ctx
        else
          put_in(ctx, [:ids, type], id_str)
        end

      is_binary(val) or is_integer(val) ->
        put_in(ctx, [:ids, key_str], to_string(val))

      true ->
        ctx
    end
  end

  defp merge_context(base, override) do
    %{
      ids: Map.merge(base.ids, override.ids),
      records: Map.merge(base.records, override.records)
    }
  end

  defp extract_override_target(opts) when is_list(opts) do
    ctx = normalize_context(opts)

    Enum.find_value(Config.entity_types() ++ Map.keys(ctx.ids), fn type ->
      case Map.fetch(ctx.ids, type) do
        {:ok, id} -> {type, id}
        :error -> nil
      end
    end)
  end

  defp extract_override_target(%{__struct__: _} = record) do
    case Entity.resolve_struct(record) do
      {:ok, type, id, _} -> {type, id}
      :error -> nil
    end
  end

  defp extract_override_target(_), do: nil

  defp get_test_override(flag_key) do
    case Process.get(@test_override_dict_key) do
      %{^flag_key => val} ->
        {:ok, val}

      _ ->
        check_caller_test_overrides(Process.get(:"$callers", []), flag_key)
    end
  end

  defp check_caller_test_overrides([], _flag_key), do: :none

  defp check_caller_test_overrides([pid | rest], flag_key) when is_pid(pid) do
    with {:dictionary, dict} <- Process.info(pid, :dictionary),
         {@test_override_dict_key, %{^flag_key => val}} <-
           List.keyfind(dict, @test_override_dict_key, 0) do
      {:ok, val}
    else
      _ -> check_caller_test_overrides(rest, flag_key)
    end
  end

  defp check_caller_test_overrides([_ | rest], flag_key),
    do: check_caller_test_overrides(rest, flag_key)

  defp hydrate_flags(flags) do
    all_overrides = Enum.flat_map(flags, &(&1.overrides || []))

    summaries_by_type =
      all_overrides
      |> Enum.group_by(& &1.entity_type, & &1.entity_id)
      |> Map.new(fn {type, ids} -> {type, Entity.fetch_many(type, ids)} end)

    known_by_key = Config.known_flags_by_key()
    local_deltas = Stats.all_local_deltas()

    Enum.map(flags, fn flag ->
      hydrated_overrides =
        Enum.map(flag.overrides || [], fn o ->
          entity =
            summaries_by_type
            |> Map.get(o.entity_type, %{})
            |> Map.get(o.entity_id) ||
              Entity.missing_summary(o.entity_type, o.entity_id)

          %{
            id: o.id,
            entity_type: o.entity_type,
            entity_id: o.entity_id,
            enabled: o.enabled,
            note: o.note,
            updated_at: o.updated_at,
            updated_by: o.updated_by,
            entity: entity
          }
        end)

      meta = Map.get(known_by_key, flag.key)

      rollout_by =
        if flag.rollout_by in [nil, ""], do: Config.default_rollout_by(), else: flag.rollout_by

      delta = Map.get(local_deltas, flag.key, Stats.local_delta(flag.key))
      flag_stats = Stats.merge(flag, delta)

      base = %{
        id: flag.id,
        key: flag.key,
        description:
          if(flag.description in [nil, ""] and meta, do: meta.description, else: flag.description),
        enabled: flag.enabled,
        rollout_percentage: flag.rollout_percentage || 0,
        rollout_by: rollout_by,
        rules: flag.rules || [],
        segment_keys: flag.segment_keys || [],
        overrides: hydrated_overrides,
        registered?: meta != nil,
        persisted?: flag.id != nil,
        updated_at: flag.updated_at,
        stats: flag_stats
      }

      Map.put(base, :health, Stats.classify_health(base, flag_stats))
    end)
  end

  defp hydrate_segments(segments, flags_by_segment) do
    all_members = Enum.flat_map(segments, &(&1.members || []))

    summaries_by_type =
      all_members
      |> Enum.group_by(& &1["entity_type"], & &1["entity_id"])
      |> Map.new(fn {type, ids} -> {type, Entity.fetch_many(type, ids)} end)

    Enum.map(segments, fn seg ->
      hydrated_members =
        Enum.map(seg.members || [], fn m ->
          type = m["entity_type"]
          id = m["entity_id"]

          entity =
            summaries_by_type
            |> Map.get(type, %{})
            |> Map.get(id) ||
              Entity.missing_summary(type, id)

          %{
            entity_type: type,
            entity_id: id,
            entity: entity
          }
        end)

      %{
        id: seg.id,
        key: seg.key,
        name: seg.name,
        description: seg.description || "",
        rules: seg.rules || [],
        members: hydrated_members,
        flag_keys: flags_by_segment |> Map.get(seg.key, []) |> Enum.sort(),
        updated_at: seg.updated_at
      }
    end)
  end

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key) when is_binary(key), do: key |> String.trim() |> String.downcase()

  defp tap_broadcast({:ok, %Flag{key: key}} = result) do
    broadcast_change(key)
    result
  end

  defp tap_broadcast(other), do: other

  defp tap_segment_broadcast({:ok, %Segment{key: key}} = result) do
    broadcast_change({:segment, key})
    result
  end

  defp tap_segment_broadcast(other), do: other

  defp broadcast_change(cache_key) do
    Cache.invalidate(cache_key)
    topic = Config.topic()
    msg = {:greenlight_updated, cache_key}

    cond do
      is_function(Config.broadcaster(), 2) ->
        Config.broadcaster().(topic, msg)

      pubsub = Config.pubsub() ->
        Phoenix.PubSub.broadcast(pubsub, topic, msg)

      true ->
        :ok
    end

    :ok
  end
end
