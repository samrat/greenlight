defmodule Greenlight do
  @moduledoc """
  Self-hosted feature flags for Elixir & Phoenix backed by your existing Ecto
  database + ETS cache, with automatic Ecto schema discovery, reusable segments,
  runtime targeting rules, live evaluation telemetry, `async: true` process
  test overrides, and a standalone LiveView dashboard.

  ## Evaluation Precedence

  1. Process-scoped test override (`put_test_override/2`)
  2. Flag prerequisites (`requires: [:parent_flag]` — evaluated for the same context; short-circuits to `{false, {:prerequisite_failed, parent_key}}` if any prerequisite is `false`)
  3. Explicit entity overrides, in configured `entities:` order (first = highest precedence)
  4. Global `enabled` toggle
  5. Attached Segments (hand-picked members or segment rules)
  6. Flag-level runtime attribute targeting rules
  7. Deterministic percentage rollout sticky by configured `rollout_by` entity
  8. Registered flag default (or `false`)
  """

  import Ecto.Query, warn: false

  alias Greenlight.{AuditLog, Cache, Config, Entity, Flag, MCPToken, Override, Segment, Stats}

  @test_override_dict_key :greenlight_test_overrides
  @watched_topics_dict_key :greenlight_watched_topics

  def child_spec(opts) do
    Cache.child_spec(opts)
  end

  # ---------------------------------------------------------------------------
  # Registry, Stats & Config Accessors
  # ---------------------------------------------------------------------------

  def known_flags, do: Config.known_flags()
  def known_flag?(flag), do: Map.has_key?(Config.known_flags_by_key(), normalize_key(flag))
  def validate_flags!, do: Config.validate_prerequisites!()
  def entities, do: Config.entities()
  def rule_field_options, do: Entity.rule_field_options()
  def topic, do: Config.topic()
  def global_topic, do: "#{topic()}:global"
  def flag_topic(flag), do: "#{topic()}:flag:#{normalize_key(flag)}"

  def entity_topic(entity_type, entity_id) do
    "#{topic()}:entity:#{normalize_key(entity_type)}:#{entity_id}"
  end

  def entity_topic(%{__struct__: _} = record) do
    case Entity.resolve_struct(record) do
      {:ok, type, id, _rec} -> entity_topic(type, id)
      :error -> nil
    end
  end

  def entity_topic(_), do: nil

  @doc """
  Idempotently watches scoped Greenlight PubSub topics for a LiveView `socket`
  (or any process via `watch/1`).

  Automatically checks `Phoenix.LiveView.connected?(socket)`, ignores `nil`
  entities, diffs against previously watched topics in the calling process,
  unsubscribes removed topics, subscribes newly added ones, and returns `socket`
  so it can be piped cleanly in `mount/3` and `handle_event/3`:

      socket
      |> assign(rider: rider, company: company, city: city)
      |> Greenlight.watch([rider, company, city])
  """
  def watch(%Phoenix.LiveView.Socket{} = socket, target) do
    if Phoenix.LiveView.connected?(socket) do
      watch(target)
    end

    socket
  end

  def watch(target \\ :all) do
    case Config.pubsub() do
      nil ->
        :ok

      pubsub ->
        desired = target |> resolve_subscription_topics() |> MapSet.new()
        current = Process.get(@watched_topics_dict_key, MapSet.new())

        current
        |> MapSet.difference(desired)
        |> Enum.each(&Phoenix.PubSub.unsubscribe(pubsub, &1))

        desired
        |> MapSet.difference(current)
        |> Enum.each(&Phoenix.PubSub.subscribe(pubsub, &1))

        Process.put(@watched_topics_dict_key, desired)
        :ok
    end
  end

  @doc """
  Unsubscribes the calling process from all topics previously registered via `watch/1-2`.
  """
  def unwatch(%Phoenix.LiveView.Socket{} = socket) do
    if Phoenix.LiveView.connected?(socket) do
      unwatch()
    end

    socket
  end

  def unwatch do
    case Config.pubsub() do
      nil ->
        Process.delete(@watched_topics_dict_key)
        :ok

      pubsub ->
        @watched_topics_dict_key
        |> Process.delete()
        |> case do
          %MapSet{} = topics -> Enum.each(topics, &Phoenix.PubSub.unsubscribe(pubsub, &1))
          _ -> :ok
        end

        :ok
    end
  end

  @doc """
  Subscribes the calling process to scoped Greenlight PubSub updates so a
  LiveView only wakes up for changes relevant to its entities (or specific flags),
  rather than every override made for unrelated users.

  Accepts:
    * a list of Ecto entity structs (e.g. `[rider, company, city]`) or context
      keyword options (`rider: rider, city_id: city.id`) — subscribes to
      `global_topic/0` plus `entity_topic/2` for each present entity
    * `[flags: [:new_editor, :surge_pricing]]` — subscribes to `flag_topic/1`
      for each listed flag
    * `:all` — subscribes to the global `topic/0` (dashboard / cache use)
  """
  def subscribe(target \\ :all) do
    case Config.pubsub() do
      nil ->
        :ok

      pubsub ->
        target
        |> resolve_subscription_topics()
        |> Enum.each(&Phoenix.PubSub.subscribe(pubsub, &1))

        :ok
    end
  end

  @doc """
  Unsubscribes the calling process from the topics subscribed by `subscribe/1`.
  """
  def unsubscribe(target \\ :all) do
    case Config.pubsub() do
      nil ->
        :ok

      pubsub ->
        target
        |> resolve_subscription_topics()
        |> Enum.each(&Phoenix.PubSub.unsubscribe(pubsub, &1))

        :ok
    end
  end

  def pubsub, do: Config.pubsub()

  def stats(flag), do: Stats.get(normalize_key(flag))
  def all_stats, do: Stats.all_local_deltas()
  def flush_stats, do: Stats.flush()

  def reset_stats(:all) do
    Stats.reset(:all)
    broadcast_change(:all, scope: :dashboard)
    :ok
  end

  def reset_stats(flag) do
    key = normalize_key(flag)
    Stats.reset(key)
    broadcast_change(key, scope: :dashboard)
    :ok
  end

  # ---------------------------------------------------------------------------
  # Evaluation API
  # ---------------------------------------------------------------------------

  def enabled?(flag, opts \\ []) do
    {result, _payload, _reason} = evaluate_payload(flag, opts)
    result
  end

  @doc """
  Evaluates `flag` for the given context and returns `{boolean, reason}`.

  Pass `track: false` inside `opts` (keyword list) to evaluate without
  incrementing live telemetry counters (used by the dashboard simulator).
  """
  def evaluate(flag, opts \\ []) do
    {result, _payload, reason} = evaluate_payload(flag, opts)
    {result, reason}
  end

  @doc """
  Returns the resolved JSON payload for `flag` when it evaluates to `true`,
  or `default` (defaults to `nil`) when the flag is `false` or has no payload.

  Entity overrides that carry a custom `payload` take precedence over the
  flag's default payload.
  """
  def payload(flag, opts \\ [], default \\ nil) do
    case evaluate_payload(flag, opts) do
      {true, nil, _reason} -> default
      {true, value, _reason} -> value
      {false, _value, _reason} -> default
    end
  end

  @doc """
  Evaluates `flag` and returns `{enabled?, payload, reason}`.

  When `enabled?` is `false`, `payload` is always `nil`.
  """
  def evaluate_payload(flag, opts \\ []) do
    flag_key = normalize_key(flag)
    {track?, eval_opts} = extract_track_opt(opts)
    known_by_key = Config.known_flags_by_key()

    {result, resolved_payload, reason} =
      case evaluate_test_override(flag_key, known_by_key) do
        {:ok, outcome} ->
          outcome

        :none ->
          ctx = normalize_context(eval_opts)
          do_evaluate_flag(flag_key, ctx, known_by_key, MapSet.new([flag_key]))
      end

    if track? do
      Stats.record(flag_key, result, reason)
    end

    {result, resolved_payload, reason}
  end

  # ---------------------------------------------------------------------------
  # Test Helpers (async-safe process overrides)
  # ---------------------------------------------------------------------------

  def put_test_override(flag, enabled, opts \\ []) when is_boolean(enabled) do
    payload_opt =
      if Keyword.has_key?(opts, :payload), do: {:ok, Keyword.get(opts, :payload)}, else: :none

    overrides =
      Process.get(@test_override_dict_key, %{})
      |> Map.put(normalize_key(flag), {enabled, payload_opt})

    Process.put(@test_override_dict_key, overrides)
    :ok
  end

  def put_test_payload(flag, payload_value) do
    put_test_override(flag, true, payload: payload_value)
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
      nil -> set_global(flag, true, opts)
      {entity_type, entity_id} -> set_override(flag, entity_type, entity_id, true, opts)
    end
  end

  def disable(flag, opts \\ []) do
    case extract_override_target(opts) do
      nil -> set_global(flag, false, opts)
      {entity_type, entity_id} -> set_override(flag, entity_type, entity_id, false, opts)
    end
  end

  def set_global(flag, enabled, opts \\ []) when is_boolean(enabled) do
    with {:ok, record} <- ensure_flag(flag, opts) do
      update_flag(
        record,
        %{enabled: enabled},
        Keyword.merge(
          [
            action: "global_toggled",
            summary:
              "Global #{if record.enabled, do: "ON", else: "OFF"} → #{if enabled, do: "ON", else: "OFF"}"
          ],
          opts
        )
      )
    end
  end

  def set_payload(flag, payload_value, opts \\ []) do
    with {:ok, record} <- ensure_flag(flag, opts) do
      summary =
        if is_nil(payload_value), do: "Cleared default payload", else: "Updated default payload"

      update_flag(
        record,
        %{payload: payload_value},
        Keyword.merge([action: "payload_updated", summary: summary], opts)
      )
    end
  end

  def create_flag(attrs, opts \\ []) when is_map(attrs) do
    %Flag{}
    |> Flag.changeset(attrs)
    |> Config.repo().insert()
    |> case do
      {:ok, %Flag{key: key} = flag} ->
        after_state = capture_flag_snapshot(key)

        record_audit(
          key,
          "flag_created",
          nil,
          after_state,
          Keyword.put_new(opts, :summary, "Created flag :#{key}")
        )

        broadcast_change(key)
        {:ok, flag}

      {:error, cs} ->
        {:error, cs}
    end
  end

  def update_flag(flag, attrs, opts \\ [])

  def update_flag(%Flag{} = flag, attrs, opts) when is_map(attrs) do
    before_state = capture_flag_snapshot(flag.key)

    flag
    |> Flag.changeset(attrs)
    |> Config.repo().update()
    |> case do
      {:ok, %Flag{key: key} = updated} ->
        after_state = capture_flag_snapshot(key)
        action = Keyword.get(opts, :action) || infer_update_action(before_state, after_state)
        summary = Keyword.get(opts, :summary) || build_update_summary(before_state, after_state)
        record_audit(key, action, before_state, after_state, Keyword.put(opts, :summary, summary))
        broadcast_change(key)
        {:ok, updated}

      {:error, cs} ->
        {:error, cs}
    end
  end

  def update_flag(flag_key, attrs, opts)
      when (is_binary(flag_key) or is_atom(flag_key)) and is_map(attrs) do
    with {:ok, record} <- ensure_flag(flag_key, opts) do
      update_flag(record, attrs, opts)
    end
  end

  def delete_flag(flag, opts \\ [])

  def delete_flag(%Flag{key: key} = flag, opts) do
    before_state = capture_flag_snapshot(key)

    flag
    |> Config.repo().delete()
    |> case do
      {:ok, deleted} ->
        record_audit(
          key,
          "flag_deleted",
          before_state,
          nil,
          Keyword.put_new(opts, :summary, "Deleted flag :#{key}")
        )

        broadcast_change(key)
        {:ok, deleted}

      {:error, cs} ->
        {:error, cs}
    end
  end

  def delete_flag(flag_key, opts) when is_binary(flag_key) or is_atom(flag_key) do
    key = normalize_key(flag_key)

    case Config.repo().get_by(Flag, key: key) do
      nil -> {:error, :not_found}
      %Flag{} = record -> delete_flag(record, opts)
    end
  end

  def set_override(flag, entity_type, entity_id, enabled, opts \\ []) when is_boolean(enabled) do
    entity_type_str = normalize_key(entity_type)
    entity_id_str = to_string(entity_id)

    with {:ok, record} <- ensure_flag(flag, opts) do
      before_state = capture_flag_snapshot(record.key)
      has_payload_opt? = Keyword.has_key?(opts, :payload)

      existing_override =
        Config.repo().get_by(Override,
          flag_id: record.id,
          entity_type: entity_type_str,
          entity_id: entity_id_str
        )

      payload_val =
        if has_payload_opt?,
          do: Keyword.get(opts, :payload),
          else: existing_override && existing_override.payload

      actor = Keyword.get(opts, :actor) || Keyword.get(opts, :updated_by)

      attrs = %{
        flag_id: record.id,
        entity_type: entity_type_str,
        entity_id: entity_id_str,
        enabled: enabled,
        payload: payload_val,
        note: Keyword.get(opts, :note, existing_override && existing_override.note),
        updated_by: Keyword.get(opts, :updated_by) || actor
      }

      changeset = Override.changeset(%Override{}, attrs)

      Config.repo().insert(
        changeset,
        on_conflict: {:replace, [:enabled, :payload, :note, :updated_by, :updated_at]},
        conflict_target: [:flag_id, :entity_type, :entity_id],
        returning: true
      )
      |> case do
        {:ok, override} ->
          after_state = capture_flag_snapshot(record.key)
          verb = if enabled, do: "ON", else: "OFF"
          payload_suffix = if not is_nil(override.payload), do: " (+ payload)", else: ""

          summary =
            "Override #{verb} #{entity_type_str}:#{truncate_id(entity_id_str)}#{payload_suffix}"

          record_audit(
            record.key,
            "override_set",
            before_state,
            after_state,
            Keyword.merge([actor: actor, summary: summary], opts)
          )

          broadcast_change(record.key, scope: {:entity, entity_type_str, entity_id_str})
          {:ok, override}

        {:error, cs} ->
          {:error, cs}
      end
    end
  end

  def delete_override(flag, entity_type, entity_id, opts \\ []) do
    key = normalize_key(flag)
    entity_type_str = normalize_key(entity_type)
    entity_id_str = to_string(entity_id)

    case Config.repo().get_by(Flag, key: key) do
      nil ->
        {:ok, 0}

      %Flag{id: flag_id} ->
        before_state = capture_flag_snapshot(key)

        {count, _} =
          from(o in Override,
            where:
              o.flag_id == ^flag_id and
                o.entity_type == ^entity_type_str and
                o.entity_id == ^entity_id_str
          )
          |> Config.repo().delete_all()

        if count > 0 do
          after_state = capture_flag_snapshot(key)

          record_audit(
            key,
            "override_deleted",
            before_state,
            after_state,
            Keyword.put_new(
              opts,
              :summary,
              "Removed override for #{entity_type_str}:#{truncate_id(entity_id_str)}"
            )
          )
        end

        broadcast_change(key, scope: {:entity, entity_type_str, entity_id_str})
        {:ok, count}
    end
  end

  def add_rule(flag, rule_attrs, opts \\ []) when is_map(rule_attrs) do
    with {:ok, record} <- ensure_flag(flag, opts) do
      field = to_string(Map.get(rule_attrs, "field") || Map.get(rule_attrs, :field) || "")
      op = to_string(Map.get(rule_attrs, "op") || Map.get(rule_attrs, :op) || "")
      value = to_string(Map.get(rule_attrs, "value") || Map.get(rule_attrs, :value) || "")

      new_rule = %{
        "id" => Ecto.UUID.generate(),
        "field" => field,
        "op" => op,
        "value" => value
      }

      update_flag(
        record,
        %{rules: (record.rules || []) ++ [new_rule]},
        Keyword.merge(
          [action: "rule_added", summary: "Added rule: #{field} #{op} #{value}"],
          opts
        )
      )
    end
  end

  def remove_rule(flag, rule_id, opts \\ []) when is_binary(rule_id) do
    with {:ok, record} <- ensure_flag(flag, opts) do
      removed = Enum.find(record.rules || [], &(Map.get(&1, "id") == rule_id))
      remaining = Enum.reject(record.rules || [], &(Map.get(&1, "id") == rule_id))

      summary =
        case removed do
          %{"field" => f, "op" => o, "value" => v} -> "Removed rule: #{f} #{o} #{v}"
          _ -> "Removed targeting rule"
        end

      update_flag(
        record,
        %{rules: remaining},
        Keyword.merge([action: "rule_removed", summary: summary], opts)
      )
    end
  end

  @doc """
  Attaches a reusable segment (by key) to `flag`.
  """
  def attach_segment(flag, segment_key, opts \\ []) do
    seg_key = normalize_key(segment_key)

    with {:ok, record} <- ensure_flag(flag, opts) do
      next_keys = Enum.uniq((record.segment_keys || []) ++ [seg_key])

      update_flag(
        record,
        %{segment_keys: next_keys},
        Keyword.merge([action: "segment_attached", summary: "Attached segment @#{seg_key}"], opts)
      )
    end
  end

  @doc """
  Detaches a reusable segment (by key) from `flag`.
  """
  def detach_segment(flag, segment_key, opts \\ []) do
    seg_key = normalize_key(segment_key)

    with {:ok, record} <- ensure_flag(flag, opts) do
      next_keys = Enum.reject(record.segment_keys || [], &(&1 == seg_key))

      update_flag(
        record,
        %{segment_keys: next_keys},
        Keyword.merge([action: "segment_detached", summary: "Detached segment @#{seg_key}"], opts)
      )
    end
  end

  def ensure_flag(flag, _opts \\ []) do
    key = normalize_key(flag)
    repo = Config.repo()

    case repo.get_by(Flag, key: key) do
      %Flag{} = existing ->
        {:ok, existing}

      nil ->
        meta =
          Map.get(Config.known_flags_by_key(), key, %{
            description: "",
            default: false,
            payload: nil
          })

        %Flag{}
        |> Flag.changeset(%{
          key: key,
          description: meta.description,
          enabled: meta.default,
          payload: meta.payload,
          rollout_by: Config.default_rollout_by()
        })
        |> repo.insert(on_conflict: :nothing, conflict_target: :key)
        |> case do
          {:ok, %Flag{id: id} = inserted} when not is_nil(id) ->
            broadcast_change(key, scope: :dashboard)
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
  # Audit Log & 1-Click Atomic Rollback
  # ---------------------------------------------------------------------------

  @doc """
  Lists recent audit log entries (newest first).

  Options:
    * `:flag` - Filter to a single flag key
    * `:allowed_flags` - Optional list of allowed flag keys (for scoped MCP leases)
    * `:limit` - Max rows (default `30`, max `200`)
  """
  def list_audit_logs(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 30) |> max(1) |> min(200)
    flag_filter = Keyword.get(opts, :flag)
    allowed_flags = Keyword.get(opts, :allowed_flags, [])

    query = from(a in AuditLog, order_by: [desc: a.seq], limit: ^limit)

    query =
      if is_binary(flag_filter) or is_atom(flag_filter) do
        if flag_filter in [nil, ""] do
          query
        else
          key = normalize_key(flag_filter)
          from(a in query, where: a.flag_key == ^key)
        end
      else
        query
      end

    query =
      if is_list(allowed_flags) and allowed_flags != [] do
        normalized = Enum.map(allowed_flags, &normalize_key/1)
        from(a in query, where: a.flag_key in ^normalized)
      else
        query
      end

    entries = Config.repo().all(query)

    entity_summaries =
      entries
      |> Enum.flat_map(fn e -> [e.before_state, e.after_state] end)
      |> fetch_override_entity_summaries()

    Enum.map(entries, fn entry ->
      %{
        id: entry.id,
        flag_key: entry.flag_key,
        action: entry.action,
        actor: entry.actor,
        summary: entry.summary,
        before_state: entry.before_state,
        after_state: entry.after_state,
        diff: build_audit_diff(entry.before_state, entry.after_state, entity_summaries),
        can_rollback?: not is_nil(entry.before_state),
        inserted_at: entry.inserted_at
      }
    end)
  end

  @doc """
  Computes a human-readable list of diff strings between two flag state snapshots.
  """
  def audit_diff(before_state, after_state) do
    summaries = fetch_override_entity_summaries([before_state, after_state])
    build_audit_diff(before_state, after_state, summaries)
  end

  @doc """
  Returns the human-readable diff that rolling back to `audit_log_id` would apply
  against the flag's current persisted state.
  """
  def preview_rollback_diff(audit_log_id) when is_binary(audit_log_id) do
    case Config.repo().get(AuditLog, audit_log_id) do
      %AuditLog{flag_key: flag_key, before_state: target_state} when is_map(target_state) ->
        current_state = capture_flag_snapshot(flag_key)
        audit_diff(current_state, target_state)

      _ ->
        []
    end
  end

  def get_audit_log(id) when is_binary(id) do
    Config.repo().get(AuditLog, id)
  end

  @doc """
  Atomically rolls a flag (including all of its entity overrides and payload)
  back to the `before_state` captured in the given `audit_log_id`.

  Records a new `"rolled_back"` audit entry so rollbacks themselves are audited
  and reversible.
  """
  def rollback_flag(audit_log_id, opts \\ []) when is_binary(audit_log_id) do
    repo = Config.repo()

    case repo.get(AuditLog, audit_log_id) do
      nil ->
        {:error, :not_found}

      %AuditLog{before_state: nil} ->
        {:error, :no_before_state}

      %AuditLog{flag_key: flag_key, before_state: target_state} = entry ->
        actor = Keyword.get(opts, :actor) || "system"

        result =
          repo.transaction(fn ->
            current_state = capture_flag_snapshot(flag_key)

            flag_attrs = %{
              key: flag_key,
              description: Map.get(target_state, "description", ""),
              enabled: Map.get(target_state, "enabled", false),
              rollout_percentage: Map.get(target_state, "rollout_percentage", 0),
              rollout_by: Map.get(target_state, "rollout_by") || Config.default_rollout_by(),
              rules: Map.get(target_state, "rules", []),
              segment_keys: Map.get(target_state, "segment_keys", []),
              payload: Map.get(target_state, "payload")
            }

            restored_flag =
              case repo.get_by(Flag, key: flag_key) do
                nil ->
                  case %Flag{} |> Flag.changeset(flag_attrs) |> repo.insert() do
                    {:ok, f} -> f
                    {:error, cs} -> repo.rollback(cs)
                  end

                %Flag{} = existing ->
                  case existing |> Flag.changeset(flag_attrs) |> repo.update() do
                    {:ok, f} -> f
                    {:error, cs} -> repo.rollback(cs)
                  end
              end

            from(o in Override, where: o.flag_id == ^restored_flag.id)
            |> repo.delete_all()

            Enum.each(Map.get(target_state, "overrides", []), fn ov ->
              ov_attrs = %{
                flag_id: restored_flag.id,
                entity_type: Map.get(ov, "entity_type"),
                entity_id: Map.get(ov, "entity_id"),
                enabled: Map.get(ov, "enabled"),
                payload: Map.get(ov, "payload"),
                note: Map.get(ov, "note"),
                updated_by: Map.get(ov, "updated_by")
              }

              case %Override{} |> Override.changeset(ov_attrs) |> repo.insert() do
                {:ok, _} -> :ok
                {:error, cs} -> repo.rollback(cs)
              end
            end)

            restored_state = capture_flag_snapshot(flag_key)
            rollback_summary = "Rolled back: #{entry.summary}"

            %AuditLog{}
            |> AuditLog.changeset(%{
              flag_key: flag_key,
              action: "rolled_back",
              actor: actor,
              summary: rollback_summary,
              before_state: current_state,
              after_state: restored_state
            })
            |> repo.insert()

            restored_flag
          end)

        case result do
          {:ok, restored_flag} ->
            broadcast_change(flag_key)
            {:ok, restored_flag}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  @doc """
  Deletes audit log entries older than `:days` (default `90`).
  Returns `{:ok, deleted_count}`.
  """
  def prune_audit_logs(opts \\ []) do
    days = opts |> Keyword.get(:days, 90) |> max(1)
    cutoff = DateTime.utc_now() |> DateTime.add(-days * 86_400, :second)

    {count, _} =
      from(a in AuditLog, where: a.inserted_at < ^cutoff)
      |> Config.repo().delete_all()

    {:ok, count}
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
        type_str = normalize_key(entity_type)
        id_str = to_string(entity_id)

        entry = %{
          "entity_type" => type_str,
          "entity_id" => id_str
        }

        seg
        |> Segment.changeset(%{members: (seg.members || []) ++ [entry]})
        |> Config.repo().update()
        |> tap_segment_broadcast(scope: {:entity, type_str, id_str})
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

        seg
        |> Segment.changeset(%{members: remaining})
        |> Config.repo().update()
        |> tap_segment_broadcast(scope: {:entity, type_str, id_str})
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

  @invalid_token_table :greenlight_invalid_tokens
  @invalid_token_ttl_ms 5_000
  @max_invalid_token_cache 2_000

  @doc """
  Creates a time-bounded, flag- and tool-scoped MCP agent Bearer lease token.

  Returns `{:ok, %Greenlight.MCPToken{}, raw_token}` — `raw_token` (`"gl_lease_..."`)
  is only returned once; only its SHA-256 hash is stored in Postgres.

  ## Attributes

    * `:label` - Human name for the lease (e.g. `"Sentry Rollout Agent"`)
    * `:permissions` - List from `[:read, :write, :admin]` (default `[:read, :write]`)
    * `:allowed_flags` - Optional list of flag keys (default `[]` = all flags)
    * `:allowed_tools` - Optional list of allowed mutating tool names (default `[]` = all in tier)
    * `:allow_entity_search` - Whether `search_entities` / `flags_for_entity` are permitted (default `true`)
    * `:ttl_minutes` - Lease duration in minutes (default `60`, max `43_200` = 30 days)
    * `:expires_at` - Explicit `%DateTime{}` override instead of `:ttl_minutes`
    * `:created_by` - Optional admin attribution (e.g. email)
  """
  def create_mcp_token(attrs) when is_map(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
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

          DateTime.add(now, ttl * 60, :second)
      end

    allow_entity_search =
      case Map.fetch(attrs, :allow_entity_search) do
        {:ok, v} when is_boolean(v) -> v
        _ ->
          case Map.fetch(attrs, "allow_entity_search") do
            {:ok, v} when is_boolean(v) -> v
            {:ok, "false"} -> false
            _ -> true
          end
      end

    token_attrs = %{
      label: Map.get(attrs, :label) || Map.get(attrs, "label") || "Agent Lease",
      token_prefix: token_prefix,
      token_hash: token_hash,
      permissions:
        Map.get(attrs, :permissions) || Map.get(attrs, "permissions") || ["read", "write"],
      allowed_flags: Map.get(attrs, :allowed_flags) || Map.get(attrs, "allowed_flags") || [],
      allowed_tools: Map.get(attrs, :allowed_tools) || Map.get(attrs, "allowed_tools") || [],
      allow_entity_search: allow_entity_search,
      approved_at: now,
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
  Creates a pending, session-bound elevation request for an MCP session
  (`Mcp-Session-Id`). No raw bearer secret is ever created or shown to the LLM.
  An authenticated admin approves the request out-of-band in `/admin/flags`.
  """
  def request_session_elevation(session_id, attrs)
      when is_binary(session_id) and session_id != "" and is_map(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    session_hash = hash_mcp_token(session_id)
    unique_hash = "sess:" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    requested_ttl =
      (Map.get(attrs, :ttl_minutes) || Map.get(attrs, "ttl_minutes") || 60)
      |> parse_ttl_minutes()

    # Pending approval window expires in 15 minutes if not approved
    pending_expires_at = DateTime.add(now, 15 * 60, :second)

    allow_entity_search =
      case Map.fetch(attrs, :allow_entity_search) do
        {:ok, v} when is_boolean(v) -> v
        _ ->
          case Map.fetch(attrs, "allow_entity_search") do
            {:ok, v} when is_boolean(v) -> v
            {:ok, "false"} -> false
            _ -> false
          end
      end

    token_attrs = %{
      label: Map.get(attrs, :label) || Map.get(attrs, "label") || "MCP Session Elevation",
      token_prefix: "session",
      token_hash: unique_hash,
      session_id_hash: session_hash,
      permissions:
        Map.get(attrs, :permissions) || Map.get(attrs, "permissions") || ["read", "write"],
      allowed_flags: Map.get(attrs, :allowed_flags) || Map.get(attrs, "allowed_flags") || [],
      allowed_tools: Map.get(attrs, :allowed_tools) || Map.get(attrs, "allowed_tools") || [],
      allow_entity_search: allow_entity_search,
      approved_at: nil,
      requested_ttl_minutes: requested_ttl,
      reason: Map.get(attrs, :reason) || Map.get(attrs, "reason"),
      expires_at: pending_expires_at
    }

    %MCPToken{}
    |> MCPToken.changeset(token_attrs)
    |> Config.repo().insert()
    |> case do
      {:ok, record} ->
        broadcast_change(:mcp_tokens)
        {:ok, record}

      {:error, cs} ->
        {:error, cs}
    end
  end

  @doc """
  Approves a `:pending` session-bound elevation request, activating its
  requested TTL immediately for that MCP session.
  """
  def approve_mcp_token(id, opts \\ []) when is_binary(id) do
    repo = Config.repo()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    case repo.get(MCPToken, id) do
      nil ->
        {:error, :not_found}

      %MCPToken{} = token ->
        case MCPToken.status(token, now) do
          :pending ->
            ttl = parse_ttl_minutes(token.requested_ttl_minutes || 60)
            active_until = DateTime.add(now, ttl * 60, :second)
            actor = Keyword.get(opts, :actor) || token.created_by

            token
            |> MCPToken.changeset(%{
              approved_at: now,
              expires_at: active_until,
              created_by: actor
            })
            |> repo.update()
            |> case do
              {:ok, updated} ->
                broadcast_change(:mcp_tokens)
                {:ok, updated}

              {:error, cs} ->
                {:error, cs}
            end

          other ->
            {:error, other}
        end
    end
  end

  @doc """
  Looks up an active, admin-approved elevation lease bound to `Mcp-Session-Id`.
  """
  def verify_mcp_session(session_id) when is_binary(session_id) and session_id != "" do
    session_hash = hash_mcp_token(session_id)
    repo = Config.repo()
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    query =
      from(t in MCPToken,
        where:
          t.session_id_hash == ^session_hash and
            not is_nil(t.approved_at) and
            is_nil(t.revoked_at) and
            t.expires_at > ^now,
        order_by: [desc: t.approved_at],
        limit: 1
      )

    case repo.one(query) do
      nil ->
        :none

      %MCPToken{} = token ->
        maybe_touch_mcp_token(repo, token, now)
        {:ok, serialize_verified_lease(token)}
    end
  end

  def verify_mcp_session(_), do: :none

  @doc """
  Verifies a raw `"gl_lease_..."` Bearer token, checking revocation, approval,
  and expiration. Uses a short bounded ETS negative-cache for invalid hashes
  to protect Postgres against unauthenticated token floods.
  """
  def verify_mcp_token("gl_lease_" <> _ = raw_token) do
    hash = hash_mcp_token(raw_token)

    if negative_cached_invalid_token?(hash) do
      {:error, :invalid}
    else
      repo = Config.repo()
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      case repo.get_by(MCPToken, token_hash: hash) do
        nil ->
          cache_invalid_token(hash)
          {:error, :invalid}

        %MCPToken{session_id_hash: sh} when not is_nil(sh) ->
          {:error, :invalid}

        %MCPToken{revoked_at: revoked_at} when not is_nil(revoked_at) ->
          {:error, :revoked}

        %MCPToken{approved_at: nil} ->
          {:error, :pending}

        %MCPToken{expires_at: expires_at} = token ->
          if DateTime.compare(now, expires_at) == :lt do
            maybe_touch_mcp_token(repo, token, now)
            {:ok, serialize_verified_lease(token)}
          else
            {:error, :expired}
          end
      end
    end
  end

  def verify_mcp_token(_), do: {:error, :invalid}

  defp serialize_verified_lease(%MCPToken{} = token) do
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

    %{
      id: token.id,
      label: token.label,
      permissions: perms,
      allowed_flags: token.allowed_flags || [],
      allowed_tools: token.allowed_tools || [],
      allow_entity_search: token.allow_entity_search != false,
      actor: actor,
      expires_at: token.expires_at
    }
  end

  def list_mcp_tokens do
    now = DateTime.utc_now()

    from(t in MCPToken, order_by: [desc: t.inserted_at], limit: 50)
    |> Config.repo().all()
    |> Enum.map(fn t ->
      status = MCPToken.status(t, now)

      %{
        id: t.id,
        label: t.label,
        token_prefix: t.token_prefix,
        permissions: t.permissions || ["read"],
        allowed_flags: t.allowed_flags || [],
        allowed_tools: t.allowed_tools || [],
        allow_entity_search: t.allow_entity_search != false,
        session_bound?: not is_nil(t.session_id_hash),
        approved_at: t.approved_at,
        requested_ttl_minutes: t.requested_ttl_minutes,
        reason: t.reason,
        expires_at: t.expires_at,
        revoked_at: t.revoked_at,
        last_used_at: t.last_used_at,
        created_by: t.created_by,
        inserted_at: t.inserted_at,
        status: status
      }
    end)
    |> Enum.sort_by(fn t ->
      rank =
        case t.status do
          :pending -> 0
          :active -> 1
          _ -> 2
        end

      {rank, -(DateTime.to_unix(t.inserted_at))}
    end)
  end

  defp negative_cached_invalid_token?(hash) do
    ensure_invalid_token_table()
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@invalid_token_table, hash) do
      [{^hash, expires_at}] when expires_at > now -> true
      [{^hash, _expired}] ->
        :ets.delete(@invalid_token_table, hash)
        false

      _ ->
        false
    end
  rescue
    ArgumentError -> false
  end

  defp cache_invalid_token(hash) do
    ensure_invalid_token_table()

    if :ets.info(@invalid_token_table, :size) < @max_invalid_token_cache do
      :ets.insert(
        @invalid_token_table,
        {hash, System.monotonic_time(:millisecond) + @invalid_token_ttl_ms}
      )
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp ensure_invalid_token_table do
    if :ets.whereis(@invalid_token_table) == :undefined do
      :ets.new(@invalid_token_table, [:named_table, :set, :public, read_concurrency: true])
    end
  rescue
    ArgumentError -> :ok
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
        preload: [overrides: ^from(o in Override, order_by: [asc: o.inserted_at, asc: o.id])]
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
          payload: meta.payload,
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
           preload: [overrides: ^from(o in Override, order_by: [asc: o.inserted_at, asc: o.id])]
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
                  payload: meta.payload,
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

            {effective_enabled, effective_payload, reason} =
              evaluate_payload(flag.key, Keyword.put([ctx: eval_ctx], :track, false))

            %{
              flag: flag,
              override: override,
              effective_enabled: effective_enabled,
              effective_payload: effective_payload,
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

  @doc """
  Evaluates `flag`'s prerequisites for a batch of `{entity_type, entity_id}`
  targets (without recording telemetry) and returns a map of
  `%{{entity_type, entity_id} => failed_prerequisite_key}` for every target
  whose prerequisites currently evaluate to `false`.

  Used by the dashboard to surface when an entity's `ON` override (or a
  candidate search target) is blocked by an unmet prerequisite.
  """
  def blocked_prerequisites_for_entities(_flag, []), do: %{}

  def blocked_prerequisites_for_entities(flag, entity_targets) when is_list(entity_targets) do
    flag_key = normalize_key(flag)
    known_by_key = Config.known_flags_by_key()

    requires =
      case Map.get(known_by_key, flag_key) do
        %{requires: list} when is_list(list) -> list
        _ -> []
      end

    if requires == [] do
      %{}
    else
      normalized_targets =
        entity_targets
        |> Enum.map(fn {type, id} -> {normalize_key(type), to_string(id)} end)
        |> Enum.uniq()

      records_by_type =
        normalized_targets
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {type, ids} -> {type, Entity.fetch_records_many(type, ids)} end)

      Enum.reduce(normalized_targets, %{}, fn {type, id} = target, acc ->
        eval_ctx =
          case records_by_type |> Map.get(type, %{}) |> Map.get(id) do
            nil ->
              %{ids: %{type => id}, records: %{}}

            record ->
              related_opts = Entity.related_context(type, record)

              merge_context(
                normalize_context(related_opts),
                %{ids: %{type => id}, records: %{type => record}}
              )
          end

        case check_prerequisites(flag_key, eval_ctx, known_by_key, MapSet.new([flag_key])) do
          :ok -> acc
          {:failed, req_key} -> Map.put(acc, target, req_key)
        end
      end)
    end
  end

  def search_entities(entity_type, query \\ "", limit \\ 10) do
    Entity.search(entity_type, query, limit)
  end

  def search_all_entities(query \\ "", limit \\ 12) do
    Entity.search_all(query, limit)
  end

  def format_reason(:test_override), do: "Test override"
  def format_reason(:prerequisite_failed), do: "Prerequisite failed"
  def format_reason({:prerequisite_failed, req_key}), do: "Requires :#{req_key}"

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

  @doc """
  Groups a list of hydrated flags (as returned by `list_flags/0`) into ordered
  visual sections based on explicit `group:` tags and auto-inferred key prefixes.

  When no flags belong to any group, returns a single ungrouped section with
  `id: nil, label: nil` so callers can render a flat list without clutter.

  Within each group, parent prerequisite flags are ordered before their
  dependent children, with alphabetical tie-breaking.
  """
  def group_flags(flags) when is_list(flags) do
    has_any_group? = Enum.any?(flags, &(not is_nil(Map.get(&1, :resolved_group))))

    if not has_any_group? do
      [%{id: nil, label: nil, flags: sort_flags_by_dependency(flags)}]
    else
      grouped = Enum.group_by(flags, &Map.get(&1, :resolved_group))

      named_sections =
        grouped
        |> Map.delete(nil)
        |> Enum.map(fn {group_name, group_flags} ->
          %{
            id: group_name,
            label: format_group_label(group_name),
            flags: sort_flags_by_dependency(group_flags)
          }
        end)
        |> Enum.sort_by(&String.downcase(&1.label))

      case Map.get(grouped, nil, []) do
        [] ->
          named_sections

        ungrouped ->
          named_sections ++
            [%{id: "__other__", label: "Other", flags: sort_flags_by_dependency(ungrouped)}]
      end
    end
  end

  @doc """
  Formats a group identifier (e.g. `"entity_tagging"` or `"AI & Studio"`) for display.
  """
  def format_group_label(nil), do: nil

  def format_group_label(group) when is_binary(group) do
    if Regex.match?(~r/^[a-z0-9_]+$/, group) do
      group
      |> String.split("_", trim: true)
      |> Enum.map_join(" ", &String.capitalize/1)
    else
      group
    end
  end

  # ---------------------------------------------------------------------------
  # Private Evaluation Helpers
  # ---------------------------------------------------------------------------

  defp evaluate_test_override(flag_key, known_by_key) do
    case get_test_override(flag_key) do
      {:ok, {value, {:ok, test_payload}}} ->
        {:ok, {value, if(value, do: test_payload, else: nil), :test_override}}

      {:ok, {value, :none}} ->
        {:ok,
         {value, if(value, do: default_registered_payload(flag_key, known_by_key), else: nil),
          :test_override}}

      {:ok, value} when is_boolean(value) ->
        {:ok,
         {value, if(value, do: default_registered_payload(flag_key, known_by_key), else: nil),
          :test_override}}

      :none ->
        :none
    end
  end

  defp do_evaluate_flag(flag_key, ctx, known_by_key, visited) do
    case check_prerequisites(flag_key, ctx, known_by_key, visited) do
      :ok ->
        snapshot = load_cached_snapshot(flag_key)
        evaluate_snapshot(flag_key, snapshot, ctx, known_by_key)

      {:failed, req_key} ->
        {false, nil, {:prerequisite_failed, req_key}}
    end
  end

  defp check_prerequisites(flag_key, ctx, known_by_key, visited) do
    requires =
      case Map.get(known_by_key, flag_key) do
        %{requires: list} when is_list(list) -> list
        _ -> []
      end

    Enum.reduce_while(requires, :ok, fn req_key, :ok ->
      if MapSet.member?(visited, req_key) do
        {:halt, {:failed, req_key}}
      else
        outcome =
          case evaluate_test_override(req_key, known_by_key) do
            {:ok, res} ->
              res

            :none ->
              do_evaluate_flag(req_key, ctx, known_by_key, MapSet.put(visited, req_key))
          end

        case outcome do
          {true, _payload, _reason} -> {:cont, :ok}
          {false, _payload, _reason} -> {:halt, {:failed, req_key}}
        end
      end
    end)
  end

  defp load_cached_snapshot(flag_key) do
    Cache.fetch(flag_key, fn ->
      case from(f in Flag, where: f.key == ^flag_key, preload: [:overrides])
           |> Config.repo().one() do
        nil ->
          :not_found

        %Flag{} = flag ->
          overrides =
            Map.new(flag.overrides, fn o ->
              {{o.entity_type, o.entity_id}, %{enabled: o.enabled, payload: o.payload}}
            end)

          rollout_by =
            if flag.rollout_by in [nil, ""], do: Config.default_rollout_by(), else: flag.rollout_by

          %{
            key: flag.key,
            enabled: flag.enabled,
            payload: flag.payload,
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

  defp evaluate_snapshot(flag_key, :not_found, _ctx, known_by_key) do
    meta = Map.get(known_by_key, flag_key)
    default = (meta && meta.default) || false
    payload = if default, do: meta && meta.payload, else: nil
    {default, payload, :default}
  end

  defp evaluate_snapshot(flag_key, snapshot, ctx, known_by_key) do
    case match_override(snapshot.overrides, ctx) do
      {:ok, entity_type, %{enabled: val, payload: ov_payload}} ->
        resolved_payload =
          cond do
            not val -> nil
            not is_nil(ov_payload) -> ov_payload
            true -> fallback_flag_payload(flag_key, snapshot.payload, known_by_key)
          end

        {val, resolved_payload, {:override, entity_type}}

      :none ->
        {enabled, reason} =
          if snapshot.enabled do
            {true, :global}
          else
            evaluate_targeting(flag_key, snapshot, ctx)
          end

        resolved_payload =
          if enabled, do: fallback_flag_payload(flag_key, snapshot.payload, known_by_key), else: nil

        {enabled, resolved_payload, reason}
    end
  end

  defp fallback_flag_payload(_flag_key, payload, _known_by_key) when not is_nil(payload),
    do: payload

  defp fallback_flag_payload(flag_key, nil, known_by_key),
    do: default_registered_payload(flag_key, known_by_key)

  defp default_registered_payload(flag_key, known_by_key) do
    case Map.get(known_by_key, flag_key) do
      %{payload: p} -> p
      _ -> nil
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

    known_flags_list = Config.known_flags()
    known_by_key = Map.new(known_flags_list, &{&1.key, &1})
    dependents_by_key = Config.dependents_by_key(known_flags_list)
    resolved_groups = resolve_flag_groups(flags, known_flags_list, known_by_key)
    local_deltas = Stats.all_local_deltas()
    entity_order = Config.entity_types() |> Enum.with_index() |> Map.new()

    Enum.map(flags, fn flag ->
      hydrated_overrides =
        (flag.overrides || [])
        |> Enum.map(fn o ->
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
            payload: o.payload,
            note: o.note,
            updated_at: o.updated_at,
            updated_by: o.updated_by,
            entity: entity
          }
        end)
        |> Enum.sort_by(fn o ->
          {
            Map.get(entity_order, o.entity_type, 999),
            o.entity_type,
            String.downcase(o.entity.label || ""),
            o.entity_id
          }
        end)

      meta = Map.get(known_by_key, flag.key)

      rollout_by =
        if flag.rollout_by in [nil, ""], do: Config.default_rollout_by(), else: flag.rollout_by

      delta = Map.get(local_deltas, flag.key, Stats.local_delta(flag.key))
      flag_stats = Stats.merge(flag, delta)
      effective_payload = if is_nil(flag.payload) and meta, do: meta.payload, else: flag.payload

      base = %{
        id: flag.id,
        key: flag.key,
        description:
          if(flag.description in [nil, ""] and meta, do: meta.description, else: flag.description),
        enabled: flag.enabled,
        payload: effective_payload,
        rollout_percentage: flag.rollout_percentage || 0,
        rollout_by: rollout_by,
        rules: flag.rules || [],
        segment_keys: flag.segment_keys || [],
        overrides: hydrated_overrides,
        group: meta && meta.group,
        resolved_group: Map.get(resolved_groups, flag.key),
        requires: (meta && meta.requires) || [],
        required_by: Map.get(dependents_by_key, flag.key, []),
        registered?: meta != nil,
        persisted?: flag.id != nil,
        updated_at: flag.updated_at,
        stats: flag_stats
      }

      Map.put(base, :health, Stats.classify_health(base, flag_stats))
    end)
  end

  defp resolve_flag_groups(flags, known_flags_list, known_by_key) do
    # Build complete universe of keys + explicit groups so auto-prefix detection
    # is consistent between list_flags/0 and get_flag/1.
    all_entries =
      (Enum.map(known_flags_list, &{&1.key, &1.group}) ++
         Enum.map(flags, fn f ->
           meta = Map.get(known_by_key, f.key)
           {f.key, meta && meta.group}
         end))
      |> Map.new()

    explicit_prefixes =
      all_entries
      |> Map.values()
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.map(fn g -> {normalize_group_prefix(g), g} end)
      |> Enum.reject(fn {p, _g} -> p == "" end)
      |> Enum.sort_by(fn {p, _g} -> -String.length(p) end)

    # 1. Explicit groups win; ungrouped flags matching an explicit group prefix join it.
    {assigned, ungrouped_keys} =
      Enum.reduce(all_entries, {%{}, []}, fn {key, explicit}, {acc, rest} ->
        cond do
          not is_nil(explicit) ->
            {Map.put(acc, key, explicit), rest}

          match = match_explicit_group_prefix(key, explicit_prefixes) ->
            {Map.put(acc, key, match), rest}

          true ->
            {acc, [key | rest]}
        end
      end)

    # 2. Auto-group remaining flags that share an underscore- or dot-delimited prefix (2+ flags).
    auto_assigned =
      ungrouped_keys
      |> Enum.group_by(&first_key_token/1)
      |> Enum.reduce(%{}, fn
        {_first, [_single]}, acc ->
          acc

        {_first, bucket}, acc ->
          sep = if Enum.any?(bucket, &String.contains?(&1, ".")), do: ".", else: "_"
          token_lists = Enum.map(bucket, &key_tokens(&1, sep))
          prefix = token_lists |> longest_common_token_prefix() |> Enum.join(sep)

          if prefix == "" do
            acc
          else
            Enum.reduce(bucket, acc, &Map.put(&2, &1, prefix))
          end
      end)

    Map.merge(auto_assigned, assigned)
  end

  defp normalize_group_prefix(group) do
    group
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "_")
    |> String.trim("_")
  end

  defp match_explicit_group_prefix(key, explicit_prefixes) do
    Enum.find_value(explicit_prefixes, fn {prefix, group_name} ->
      if key == prefix or String.starts_with?(key, prefix <> "_") or
           String.starts_with?(key, prefix <> ".") do
        group_name
      else
        nil
      end
    end)
  end

  defp first_key_token(key) do
    sep = if String.contains?(key, "."), do: ".", else: "_"
    key |> key_tokens(sep) |> List.first("")
  end

  defp key_tokens(key, sep), do: String.split(key, sep, trim: true)

  defp longest_common_token_prefix([first | rest]) do
    Enum.reduce(rest, first, fn tokens, acc ->
      acc
      |> Enum.zip(tokens)
      |> Enum.take_while(fn {a, b} -> a == b end)
      |> Enum.map(&elem(&1, 0))
    end)
  end

  defp longest_common_token_prefix([]), do: []

  defp sort_flags_by_dependency(flags) do
    by_key = Map.new(flags, &{&1.key, &1})
    key_set = MapSet.new(Map.keys(by_key))

    in_degree =
      Map.new(flags, fn f ->
        deps =
          (Map.get(f, :requires) || [])
          |> Enum.filter(&(&1 != f.key and MapSet.member?(key_set, &1)))
          |> Enum.uniq()

        {f.key, length(deps)}
      end)

    children_map =
      Enum.reduce(flags, %{}, fn f, acc ->
        (Map.get(f, :requires) || [])
        |> Enum.filter(&(&1 != f.key and MapSet.member?(key_set, &1)))
        |> Enum.uniq()
        |> Enum.reduce(acc, fn parent, inner ->
          Map.update(inner, parent, [f.key], &[f.key | &1])
        end)
      end)

    initial_ready =
      in_degree
      |> Enum.filter(fn {_k, deg} -> deg == 0 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    ordered_keys = topo_sort_keys(initial_ready, in_degree, children_map, [])

    remaining_keys =
      (Map.keys(by_key) -- ordered_keys)
      |> Enum.sort()

    Enum.map(ordered_keys ++ remaining_keys, &Map.fetch!(by_key, &1))
  end

  defp topo_sort_keys([], _in_degree, _children_map, acc), do: Enum.reverse(acc)

  defp topo_sort_keys([current | rest_ready], in_degree, children_map, acc) do
    children = Map.get(children_map, current, [])

    {next_in_degree, newly_ready} =
      Enum.reduce(children, {in_degree, []}, fn child, {deg_acc, ready_acc} ->
        new_deg = Map.get(deg_acc, child, 1) - 1
        updated_deg = Map.put(deg_acc, child, new_deg)

        if new_deg == 0 do
          {updated_deg, [child | ready_acc]}
        else
          {updated_deg, ready_acc}
        end
      end)

    next_ready = (rest_ready ++ newly_ready) |> Enum.sort()
    topo_sort_keys(next_ready, next_in_degree, children_map, [current | acc])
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

  defp capture_flag_snapshot(flag_key) do
    case from(f in Flag,
           where: f.key == ^flag_key,
           preload: [overrides: ^from(o in Override, order_by: [asc: o.entity_type, asc: o.entity_id])]
         )
         |> Config.repo().one() do
      nil ->
        nil

      %Flag{} = f ->
        %{
          "key" => f.key,
          "description" => f.description || "",
          "enabled" => f.enabled,
          "rollout_percentage" => f.rollout_percentage || 0,
          "rollout_by" => f.rollout_by || Config.default_rollout_by(),
          "rules" => f.rules || [],
          "segment_keys" => f.segment_keys || [],
          "payload" => f.payload,
          "overrides" =>
            Enum.map(f.overrides || [], fn o ->
              %{
                "entity_type" => o.entity_type,
                "entity_id" => o.entity_id,
                "enabled" => o.enabled,
                "payload" => o.payload,
                "note" => o.note,
                "updated_by" => o.updated_by
              }
            end)
        }
    end
  end

  defp record_audit(_flag_key, _action, same, same, _opts), do: :noop

  defp record_audit(flag_key, action, before_state, after_state, opts) do
    actor = Keyword.get(opts, :actor) || Keyword.get(opts, :updated_by) || "system"
    summary = Keyword.get(opts, :summary) || action

    %AuditLog{}
    |> AuditLog.changeset(%{
      flag_key: flag_key,
      action: action,
      actor: actor,
      summary: summary,
      before_state: before_state,
      after_state: after_state
    })
    |> Config.repo().insert()
  end

  defp infer_update_action(before_state, after_state) do
    cond do
      is_nil(before_state) ->
        "flag_updated"

      before_state["enabled"] != after_state["enabled"] ->
        "global_toggled"

      before_state["rollout_percentage"] != after_state["rollout_percentage"] or
          before_state["rollout_by"] != after_state["rollout_by"] ->
        "rollout_updated"

      before_state["payload"] != after_state["payload"] ->
        "payload_updated"

      before_state["rules"] != after_state["rules"] ->
        "rules_updated"

      before_state["segment_keys"] != after_state["segment_keys"] ->
        "segments_updated"

      true ->
        "flag_updated"
    end
  end

  defp build_update_summary(nil, _after_state), do: "Updated flag"

  defp build_update_summary(before_state, after_state) do
    parts =
      []
      |> maybe_add_diff(
        before_state["enabled"] != after_state["enabled"],
        "Global #{if before_state["enabled"], do: "ON", else: "OFF"} → #{if after_state["enabled"], do: "ON", else: "OFF"}"
      )
      |> maybe_add_diff(
        before_state["rollout_percentage"] != after_state["rollout_percentage"] or
          before_state["rollout_by"] != after_state["rollout_by"],
        "Rollout #{before_state["rollout_percentage"]}% → #{after_state["rollout_percentage"]}% (#{after_state["rollout_by"]})"
      )
      |> maybe_add_diff(
        before_state["payload"] != after_state["payload"],
        if(is_nil(after_state["payload"]), do: "Cleared default payload", else: "Updated default payload")
      )
      |> maybe_add_diff(
        before_state["description"] != after_state["description"],
        "Updated description"
      )
      |> maybe_add_diff(
        before_state["segment_keys"] != after_state["segment_keys"],
        "Updated segments"
      )
      |> maybe_add_diff(
        before_state["rules"] != after_state["rules"],
        "Updated targeting rules"
      )

    case Enum.reverse(parts) do
      [] -> "Updated flag"
      list -> Enum.join(list, " · ")
    end
  end

  defp maybe_add_diff(acc, true, text), do: [text | acc]
  defp maybe_add_diff(acc, false, _text), do: acc

  defp fetch_override_entity_summaries(states) do
    states
    |> Enum.flat_map(fn
      %{"overrides" => overrides} when is_list(overrides) -> overrides
      _ -> []
    end)
    |> Enum.filter(fn o -> is_binary(o["entity_type"]) and is_binary(o["entity_id"]) end)
    |> Enum.group_by(& &1["entity_type"], & &1["entity_id"])
    |> Map.new(fn {type, ids} -> {type, Entity.fetch_many(type, ids)} end)
  end

  defp build_audit_diff(nil, _after_state, _entity_summaries), do: ["Initial creation"]
  defp build_audit_diff(_before_state, nil, _entity_summaries), do: ["Flag deleted"]

  defp build_audit_diff(before_state, after_state, entity_summaries) do
    scalar_diffs =
      []
      |> maybe_add_diff(
        before_state["enabled"] != after_state["enabled"],
        "global: #{on_off(before_state["enabled"])} → #{on_off(after_state["enabled"])}"
      )
      |> maybe_add_diff(
        before_state["rollout_percentage"] != after_state["rollout_percentage"] or
          before_state["rollout_by"] != after_state["rollout_by"],
        "rollout: #{before_state["rollout_percentage"]}%/#{before_state["rollout_by"]} → #{after_state["rollout_percentage"]}%/#{after_state["rollout_by"]}"
      )
      |> maybe_add_diff(
        before_state["payload"] != after_state["payload"],
        "payload: #{format_short_json(before_state["payload"])} → #{format_short_json(after_state["payload"])}"
      )
      |> maybe_add_diff(
        before_state["description"] != after_state["description"],
        "description changed"
      )
      |> Enum.reverse()

    scalar_diffs ++
      diff_segments(before_state["segment_keys"], after_state["segment_keys"]) ++
      diff_rules(before_state["rules"], after_state["rules"]) ++
      diff_overrides(before_state["overrides"], after_state["overrides"], entity_summaries)
  end

  defp diff_segments(before_keys, after_keys) do
    before_set = MapSet.new(before_keys || [])
    after_set = MapSet.new(after_keys || [])

    added =
      MapSet.difference(after_set, before_set)
      |> Enum.sort()
      |> Enum.map(&"+segment @#{&1}")

    removed =
      MapSet.difference(before_set, after_set)
      |> Enum.sort()
      |> Enum.map(&"-segment @#{&1}")

    added ++ removed
  end

  defp diff_rules(before_rules, after_rules) do
    before_norm = Enum.map(before_rules || [], &rule_signature/1)
    after_norm = Enum.map(after_rules || [], &rule_signature/1)

    added = (after_norm -- before_norm) |> Enum.map(&"+rule #{format_rule_sig(&1)}")
    removed = (before_norm -- after_norm) |> Enum.map(&"-rule #{format_rule_sig(&1)}")

    added ++ removed
  end

  defp rule_signature(r) when is_map(r) do
    {r["field"] || r[:field] || "", r["op"] || r[:op] || "", r["value"] || r[:value] || ""}
  end

  defp format_rule_sig({field, op, value}), do: "#{field} #{op} #{value}"

  defp diff_overrides(before_list, after_list, entity_summaries) do
    before_map = Map.new(before_list || [], fn o -> {{o["entity_type"], o["entity_id"]}, o} end)
    after_map = Map.new(after_list || [], fn o -> {{o["entity_type"], o["entity_id"]}, o} end)

    keys =
      MapSet.union(MapSet.new(Map.keys(before_map)), MapSet.new(Map.keys(after_map)))
      |> Enum.sort()

    Enum.flat_map(keys, fn {type, id} = key ->
      before_ov = Map.get(before_map, key)
      after_ov = Map.get(after_map, key)
      target = format_override_target(type, id, entity_summaries)

      case {before_ov, after_ov} do
        {nil, %{} = ov} ->
          payload_suffix =
            if is_nil(ov["payload"]),
              do: "",
              else: " (payload: #{format_short_json(ov["payload"])})"

          ["+override #{target}: #{on_off(ov["enabled"])}#{payload_suffix}"]

        {%{} = ov, nil} ->
          ["-override #{target} (was #{on_off(ov["enabled"])})"]

        {%{} = b, %{} = a} ->
          []
          |> maybe_add_diff(
            b["enabled"] != a["enabled"],
            "override #{target}: #{on_off(b["enabled"])} → #{on_off(a["enabled"])}"
          )
          |> maybe_add_diff(
            b["payload"] != a["payload"],
            "override #{target} payload: #{format_short_json(b["payload"])} → #{format_short_json(a["payload"])}"
          )
          |> maybe_add_diff(
            (b["note"] || "") != (a["note"] || ""),
            "override #{target}: note updated"
          )
          |> Enum.reverse()
      end
    end)
  end

  defp format_override_target(type, id, entity_summaries) do
    label =
      case entity_summaries |> Map.get(type, %{}) |> Map.get(id) do
        %{label: l} when is_binary(l) and l != "" -> l
        _ -> truncate_id(to_string(id))
      end

    "#{type} #{label}"
  end

  defp on_off(true), do: "ON"
  defp on_off(false), do: "OFF"
  defp on_off(other), do: to_string(other)

  defp format_short_json(nil), do: "null"

  defp format_short_json(val) do
    str = Jason.encode!(val)
    if String.length(str) > 48, do: String.slice(str, 0, 45) <> "…", else: str
  end

  defp truncate_id(id) when is_binary(id) do
    if String.length(id) > 12, do: String.slice(id, 0, 8) <> "…", else: id
  end

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key) when is_binary(key), do: key |> String.trim() |> String.downcase()

  defp tap_broadcast({:ok, %Flag{key: key}} = result) do
    broadcast_change(key)
    result
  end

  defp tap_broadcast(other), do: other

  defp tap_segment_broadcast(result, opts \\ [])

  defp tap_segment_broadcast({:ok, %Segment{key: key}} = result, opts) do
    broadcast_change({:segment, key}, opts)
    result
  end

  defp tap_segment_broadcast(other, _opts), do: other

  defp resolve_subscription_topics(:all), do: [topic()]

  defp resolve_subscription_topics(opts) when is_list(opts) do
    if Keyword.keyword?(opts) and Keyword.has_key?(opts, :flags) do
      known_by_key = Config.known_flags_by_key()

      flag_topics =
        opts
        |> Keyword.get(:flags, [])
        |> Enum.flat_map(fn flag ->
          key = normalize_key(flag)
          [key | Config.transitive_prerequisites(key, known_by_key)]
        end)
        |> Enum.uniq()
        |> Enum.map(&flag_topic/1)

      rest = Keyword.delete(opts, :flags)

      entity_topics =
        if rest == [] do
          []
        else
          ctx = normalize_context(rest)

          [global_topic() | Enum.map(ctx.ids, fn {type, id} -> entity_topic(type, id) end)]
        end

      Enum.uniq(flag_topics ++ entity_topics)
    else
      ctx = normalize_context(opts)

      [global_topic() | Enum.map(ctx.ids, fn {type, id} -> entity_topic(type, id) end)]
      |> Enum.uniq()
    end
  end

  defp resolve_subscription_topics(%{__struct__: _} = record) do
    case entity_topic(record) do
      nil -> [global_topic()]
      et -> [global_topic(), et]
    end
  end

  defp resolve_subscription_topics(_), do: [global_topic()]

  defp broadcast_change(cache_key, opts \\ []) do
    Cache.invalidate(cache_key)
    maybe_pg_notify(cache_key)
    msg = {:greenlight_updated, cache_key}

    scope =
      if cache_key == :mcp_tokens do
        :dashboard
      else
        Keyword.get(opts, :scope, :global)
      end

    topics =
      [topic()] ++
        case scope do
          :dashboard ->
            []

          {:entity, entity_type, entity_id} ->
            base = [entity_topic(entity_type, entity_id)]
            if is_binary(cache_key), do: [flag_topic(cache_key) | base], else: base

          :global ->
            base = [global_topic()]
            if is_binary(cache_key), do: [flag_topic(cache_key) | base], else: base
        end

    Enum.each(Enum.uniq(topics), fn t ->
      publish_message(t, msg)
    end)

    :ok
  end

  defp publish_message(topic_name, msg) do
    cond do
      is_function(Config.broadcaster(), 2) ->
        Config.broadcaster().(topic_name, msg)

      pubsub = Config.pubsub() ->
        Phoenix.PubSub.broadcast(pubsub, topic_name, msg)

      true ->
        :ok
    end
  end

  defp maybe_pg_notify(cache_key) do
    if Config.pg_notify?() do
      try do
        repo = Config.repo()

        if Keyword.get(repo.config(), :pool) != Ecto.Adapters.SQL.Sandbox do
          channel = Config.pg_notify_channel()
          payload = Cache.encode_notify_payload(cache_key)
          repo.query("SELECT pg_notify($1, $2)", [channel, payload])
        end
      rescue
        _ -> :ok
      end
    end

    :ok
  end
end
