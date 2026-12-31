defmodule Greenlight.Config do
  @moduledoc """
  Runtime configuration reader for `Greenlight` with automatic Ecto schema
  introspection so the common setup takes just a few lines:

      config :greenlight,
        repo: MyApp.Repo,
        pubsub: MyApp.PubSub,
        entities: [
          user: MyApp.Accounts.User,
          team: MyApp.Teams.Team
        ]

  Every inferred entity option (`:label`, `:search`, `:badges`, `:attributes`,
  `:order_by`, `:related`, `:title`, `:singular`) can still be overridden via
  a keyword list (`user: [schema: MyApp.Accounts.User, label: :username]`), or
  replaced with a custom `@behaviour Greenlight.Entity` module.
  """

  @label_candidates [:email, :name, :username, :handle, :slug, :title]
  @search_candidates [:email, :name, :username, :handle, :slug, :title]
  @badge_candidates [:role, :status, :plan, :tier, :tier_override, :type]
  @sensitive_pattern ~r/(password|hash|token|secret|api_key|salt|ssn|credit|phone|dob|stripe|otp|totp|two_factor|recovery|encrypted|private_key|oauth|credential|billing|card)/i

  def all do
    Application.get_all_env(:greenlight)
  end

  def repo do
    Application.fetch_env!(:greenlight, :repo)
  end

  def pubsub do
    Application.get_env(:greenlight, :pubsub)
  end

  def broadcaster do
    Application.get_env(:greenlight, :broadcaster)
  end

  def cache_enabled? do
    Application.get_env(:greenlight, :cache_enabled, true)
  end

  def cache_ttl_ms do
    Application.get_env(:greenlight, :cache_ttl_ms, :timer.minutes(5))
  end

  def stats_flush_interval_ms do
    Application.get_env(:greenlight, :stats_flush_interval_ms, :timer.seconds(60))
  end

  def topic do
    Application.get_env(:greenlight, :topic, "greenlight:updates")
  end

  def pg_notify? do
    Application.get_env(:greenlight, :pg_notify, false)
  end

  def pg_notify_channel do
    Application.get_env(:greenlight, :pg_notify_channel, "greenlight_updates")
  end

  @doc """
  Returns registered flag definitions normalized into maps.

  `:flags` in `:greenlight` config may be:
    * a module implementing `flags/0` (see `Greenlight.Flags`) — recommended so
      Phoenix code reloading picks up flag changes without restarting the server
    * a `{module, function, args}` MFA tuple or 0-arity function returning a list
    * a list of `key: "description"`, `key: [description: "...", default: false, group: :billing, requires: [:parent]]`, or `:key`
  """
  def known_flags do
    Application.get_env(:greenlight, :flags, [])
    |> resolve_raw_flags()
    |> Enum.map(&normalize_flag/1)
  end

  @doc """
  Validates that no registered flags form a circular `requires:` dependency.
  Raises `ArgumentError` if a cycle is detected.
  """
  def validate_prerequisites! do
    case validate_prerequisites(known_flags()) do
      :ok ->
        :ok

      {:error, {:cycle, path}} ->
        chain = Enum.map_join(path, " -> ", &":#{&1}")
        raise ArgumentError, "Circular Greenlight flag prerequisite detected: #{chain}"
    end
  end

  @doc """
  Checks a list of normalized flag definitions for circular `requires:` dependencies.
  Returns `:ok` or `{:error, {:cycle, [flag_key, ...]}}`.
  """
  def validate_prerequisites(flags \\ known_flags()) when is_list(flags) do
    graph = Map.new(flags, fn f -> {f.key, Map.get(f, :requires, [])} end)
    keys = Enum.map(flags, & &1.key)

    keys
    |> Enum.reduce_while({:ok, MapSet.new()}, fn key, {:ok, done} ->
      if MapSet.member?(done, key) do
        {:cont, {:ok, done}}
      else
        case dfs_check_cycle(key, graph, [], MapSet.new(), done) do
          {:ok, next_done} -> {:cont, {:ok, next_done}}
          {:error, _} = err -> {:halt, err}
        end
      end
    end)
    |> case do
      {:ok, _done} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc """
  Returns all transitive prerequisite flag keys for `flag_key` (cycle-safe).
  """
  def transitive_prerequisites(flag_key, known_by_key \\ known_flags_by_key()) do
    key = normalize_key(flag_key)
    collect_prerequisites(key, known_by_key, MapSet.new([key]), [])
  end

  @doc """
  Returns a map of `%{parent_key => [dependent_child_key, ...]}` from registered flags.
  """
  def dependents_by_key(flags \\ known_flags()) do
    flags
    |> Enum.reduce(%{}, fn flag, acc ->
      Enum.reduce(Map.get(flag, :requires, []), acc, fn req_key, inner ->
        Map.update(inner, req_key, [flag.key], &[flag.key | &1])
      end)
    end)
    |> Map.new(fn {k, children} -> {k, children |> Enum.uniq() |> Enum.sort()} end)
  end

  defp resolve_raw_flags(nil), do: []
  defp resolve_raw_flags(list) when is_list(list), do: list
  defp resolve_raw_flags(fun) when is_function(fun, 0), do: fun.()

  defp resolve_raw_flags({mod, fun, args})
       when is_atom(mod) and is_atom(fun) and is_list(args) do
    apply(mod, fun, args)
  end

  defp resolve_raw_flags(mod) when is_atom(mod) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, :flags, 0) do
      mod.flags()
    else
      raise ArgumentError,
            "Greenlight :flags module #{inspect(mod)} must be loaded and export flags/0"
    end
  end

  defp normalize_flag({key, desc}) when is_binary(desc) do
    %{
      key: normalize_key(key),
      description: desc,
      default: false,
      payload: nil,
      group: nil,
      requires: []
    }
  end

  defp normalize_flag({key, opts}) when is_list(opts) do
    %{
      key: normalize_key(key),
      description: Keyword.get(opts, :description, ""),
      default: Keyword.get(opts, :default, false),
      payload: Keyword.get(opts, :payload, nil),
      group: normalize_group(Keyword.get(opts, :group)),
      requires: normalize_requires(Keyword.get(opts, :requires))
    }
  end

  defp normalize_flag({key, %{} = opts}) do
    %{
      key: normalize_key(key),
      description: Map.get(opts, :description, ""),
      default: Map.get(opts, :default, false),
      payload: Map.get(opts, :payload, nil),
      group: normalize_group(Map.get(opts, :group)),
      requires: normalize_requires(Map.get(opts, :requires))
    }
  end

  defp normalize_flag(key) when is_atom(key) or is_binary(key) do
    %{
      key: normalize_key(key),
      description: "",
      default: false,
      payload: nil,
      group: nil,
      requires: []
    }
  end

  defp normalize_group(nil), do: nil
  defp normalize_group(group) when is_atom(group), do: Atom.to_string(group)

  defp normalize_group(group) when is_binary(group) do
    case String.trim(group) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_group(_), do: nil

  defp normalize_requires(nil), do: []
  defp normalize_requires(key) when is_atom(key) or is_binary(key), do: normalize_requires([key])

  defp normalize_requires(list) when is_list(list) do
    list
    |> Enum.flat_map(fn
      nil ->
        []

      k when is_atom(k) ->
        [Atom.to_string(k)]

      k when is_binary(k) ->
        case normalize_key(k) do
          "" -> []
          norm -> [norm]
        end

      _ ->
        []
    end)
    |> Enum.uniq()
  end

  defp normalize_requires(_), do: []

  defp dfs_check_cycle(node, graph, path, visiting, done) do
    cond do
      MapSet.member?(visiting, node) ->
        cycle_start = path |> Enum.reverse() |> Enum.drop_while(&(&1 != node))
        {:error, {:cycle, cycle_start ++ [node]}}

      MapSet.member?(done, node) ->
        {:ok, done}

      true ->
        next_visiting = MapSet.put(visiting, node)
        next_path = [node | path]
        neighbors = Map.get(graph, node, [])

        neighbors
        |> Enum.reduce_while({:ok, done}, fn neighbor, {:ok, acc_done} ->
          case dfs_check_cycle(neighbor, graph, next_path, next_visiting, acc_done) do
            {:ok, updated_done} -> {:cont, {:ok, updated_done}}
            {:error, _} = err -> {:halt, err}
          end
        end)
        |> case do
          {:ok, final_done} -> {:ok, MapSet.put(final_done, node)}
          {:error, _} = err -> err
        end
    end
  end

  defp collect_prerequisites(flag_key, known_by_key, visited, acc) do
    requires =
      case Map.get(known_by_key, flag_key) do
        %{requires: list} when is_list(list) -> list
        _ -> []
      end

    Enum.reduce(requires, acc, fn req_key, inner_acc ->
      if MapSet.member?(visited, req_key) do
        inner_acc
      else
        next_visited = MapSet.put(visited, req_key)
        collect_prerequisites(req_key, known_by_key, next_visited, [req_key | inner_acc])
      end
    end)
    |> Enum.uniq()
  end

  def known_flags_by_key do
    Map.new(known_flags(), &{&1.key, &1})
  end

  @doc """
  Returns configured entities in precedence order (first = highest precedence).
  """
  def entities do
    raw = Application.get_env(:greenlight, :entities, [])
    normalized = Enum.map(raw, &normalize_entity/1)

    schema_to_type =
      normalized
      |> Enum.filter(&(&1.mode == :schema))
      |> Map.new(&{&1.schema, &1.type})

    Enum.map(normalized, &maybe_infer_related(&1, schema_to_type))
  end

  def entity_by_type(type) do
    type_str = normalize_key(type)
    Enum.find(entities(), &(&1.type == type_str))
  end

  def entity_by_schema(schema_mod) when is_atom(schema_mod) do
    Enum.find(entities(), fn e -> e.mode == :schema and e.schema == schema_mod end)
  end

  def entity_types do
    Enum.map(entities(), & &1.type)
  end

  @doc """
  Default stickiness key for percentage rollouts (broadest configured entity,
  or `"entity"` when no entities are configured).
  """
  def default_rollout_by do
    case List.last(entities()) do
      %{type: type} -> type
      nil -> "entity"
    end
  end

  def valid_rollout_by do
    case entity_types() do
      [] -> ["entity"]
      types -> types
    end
  end

  # ---------------------------------------------------------------------------
  # Entity Normalization & Ecto Schema Introspection
  # ---------------------------------------------------------------------------

  defp normalize_entity({key, mod}) when is_atom(mod) do
    if ecto_schema?(mod) do
      normalize_schema_entity(key, mod, [])
    else
      normalize_module_entity(key, mod, [])
    end
  end

  defp normalize_entity({key, opts}) when is_list(opts) do
    case Keyword.get(opts, :module) do
      mod when is_atom(mod) and not is_nil(mod) ->
        normalize_module_entity(key, mod, opts)

      _ ->
        schema = Keyword.fetch!(opts, :schema)
        normalize_schema_entity(key, schema, opts)
    end
  end

  defp normalize_module_entity(key, mod, opts) do
    type = normalize_key(key)
    singular = Keyword.get(opts, :singular, humanize(type))
    title = Keyword.get(opts, :title, singular <> "s")

    %{
      type: type,
      key_atom: if(is_atom(key), do: key, else: String.to_atom(type)),
      mode: :module,
      module: mod,
      schema: nil,
      title: title,
      singular: singular,
      related: Keyword.get(opts, :related),
      related_explicit?: Keyword.has_key?(opts, :related)
    }
  end

  defp normalize_schema_entity(key, schema, opts) do
    type = normalize_key(key)
    singular = Keyword.get(opts, :singular, humanize(type))
    title = Keyword.get(opts, :title, singular <> "s")
    fields = schema.__schema__(:fields)
    [pk | _] = schema.__schema__(:primary_key)
    pk_type = schema.__schema__(:type, pk)

    label = Keyword.get_lazy(opts, :label, fn -> infer_label(fields, pk) end)
    search = Keyword.get_lazy(opts, :search, fn -> infer_search(schema, fields) end)
    badges = Keyword.get_lazy(opts, :badges, fn -> infer_badges(schema, fields) end)
    order_by = Keyword.get_lazy(opts, :order_by, fn -> infer_order_by(fields) end)

    raw_attrs =
      Keyword.get_lazy(opts, :attributes, fn ->
        infer_attributes(schema, fields, search, badges)
      end)

    %{
      type: type,
      key_atom: if(is_atom(key), do: key, else: String.to_atom(type)),
      mode: :schema,
      module: nil,
      schema: schema,
      pk: pk,
      pk_type: pk_type,
      title: title,
      singular: singular,
      label: label,
      search: search,
      badges: badges,
      order_by: order_by,
      attributes: normalize_attributes(raw_attrs, type, schema),
      related: Keyword.get(opts, :related),
      related_explicit?: Keyword.has_key?(opts, :related),
      related_assocs: []
    }
  end

  defp ecto_schema?(mod) do
    Code.ensure_loaded?(mod) and function_exported?(mod, :__schema__, 1)
  end

  defp infer_label(fields, pk) do
    Enum.find(@label_candidates, pk, &(&1 in fields))
  end

  defp infer_search(schema, fields) do
    @search_candidates
    |> Enum.filter(fn f ->
      f in fields and schema.__schema__(:type, f) == :string and safe_field?(f)
    end)
  end

  defp infer_badges(schema, fields) do
    @badge_candidates
    |> Enum.filter(fn f ->
      f in fields and safe_field?(f) and
        (enum_field?(schema, f) or schema.__schema__(:type, f) == :string)
    end)
  end

  defp infer_order_by(fields) do
    []
    |> then(fn acc ->
      if :last_seen_at in fields, do: acc ++ [desc_nulls_last: :last_seen_at], else: acc
    end)
    |> then(fn acc -> if :inserted_at in fields, do: acc ++ [desc: :inserted_at], else: acc end)
  end

  defp infer_attributes(schema, fields, search, badges) do
    (search ++ badges)
    |> Enum.uniq()
    |> Enum.filter(fn f ->
      f in fields and safe_field?(f) and
        (enum_field?(schema, f) or schema.__schema__(:type, f) == :string)
    end)
  end

  defp maybe_infer_related(%{mode: :schema} = entity, schema_to_type) do
    assocs =
      entity.schema.__schema__(:associations)
      |> Enum.map(fn assoc_name -> {assoc_name, entity.schema.__schema__(:association, assoc_name)} end)

    related_assocs =
      assocs
      |> Enum.flat_map(fn
        {assoc_name, %Ecto.Association.BelongsTo{related: target_schema}}
        when target_schema != entity.schema ->
          case Map.get(schema_to_type, target_schema) do
            nil -> []
            target_type -> [{assoc_name, target_type}]
          end

        {assoc_name, %Ecto.Association.HasThrough{through: through}} ->
          case resolve_through_schema(entity.schema, through) do
            target_schema when target_schema != nil and target_schema != entity.schema ->
              case Map.get(schema_to_type, target_schema) do
                nil -> []
                target_type -> [{assoc_name, target_type}]
              end

            _ ->
              []
          end

        {assoc_name, %Ecto.Association.Has{related: target_schema}}
        when target_schema != entity.schema ->
          case Map.get(schema_to_type, target_schema) do
            nil -> []
            target_type -> [{assoc_name, target_type}]
          end

        _ ->
          []
      end)

    related =
      if entity.related_explicit? do
        entity.related
      else
        inferred =
          assocs
          |> Enum.flat_map(fn
            {_assoc_name, %Ecto.Association.BelongsTo{related: target_schema, owner_key: fk}}
            when target_schema != entity.schema ->
              case Map.get(schema_to_type, target_schema) do
                nil -> []
                target_type -> [{String.to_atom("#{target_type}_id"), fk}]
              end

            _ ->
              []
          end)
          |> Enum.uniq_by(&elem(&1, 0))

        if inferred == [], do: nil, else: inferred
      end

    %{entity | related: related, related_assocs: related_assocs}
  end

  defp maybe_infer_related(entity, _schema_to_type), do: entity

  defp resolve_through_schema(schema, []), do: schema

  defp resolve_through_schema(schema, [step | rest]) do
    case schema.__schema__(:association, step) do
      %{related: next_schema} -> resolve_through_schema(next_schema, rest)
      _ -> nil
    end
  end

  defp normalize_attributes(attrs, entity_type, schema) when is_list(attrs) do
    Enum.map(attrs, fn
      {field, label} when is_atom(field) ->
        build_attr_def(entity_type, schema, field, to_string(label))

      field when is_atom(field) ->
        build_attr_def(
          entity_type,
          schema,
          field,
          "#{humanize(entity_type)} #{humanize(Atom.to_string(field))}"
        )
    end)
  end

  defp build_attr_def(entity_type, schema, field, label) do
    hints = introspect_enum_values(schema, field)

    display_label =
      case hints do
        [] -> label
        vals -> "#{label} (#{Enum.join(vals, " / ")})"
      end

    %{
      field: field,
      key: "#{entity_type}.#{field}",
      label: display_label,
      hints: hints
    }
  end

  defp enum_field?(schema, field), do: introspect_enum_values(schema, field) != []

  defp introspect_enum_values(schema, field) do
    case schema.__schema__(:type, field) do
      {:parameterized, {Ecto.Enum, %{mappings: mappings}}} ->
        Enum.map(mappings, fn {atom_val, _db_val} -> Atom.to_string(atom_val) end)

      {:parameterized, Ecto.Enum, %{mappings: mappings}} ->
        Enum.map(mappings, fn {atom_val, _db_val} -> Atom.to_string(atom_val) end)

      _ ->
        []
    end
  end

  defp safe_field?(field) do
    not Regex.match?(@sensitive_pattern, Atom.to_string(field))
  end

  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key) when is_binary(key), do: key |> String.trim() |> String.downcase()

  defp humanize(str) do
    str
    |> String.split("_")
    |> Enum.map_join(" ", &String.capitalize/1)
  end
end
