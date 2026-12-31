defmodule Greenlight.Entity do
  @moduledoc """
  Entity discovery, search, hydration, and attribute extraction for both
  declarative Ecto schema configs and custom `@behaviour Greenlight.Entity` modules.
  """

  import Ecto.Query, warn: false

  alias Greenlight.Config

  @type summary :: %{
          required(:id) => String.t(),
          required(:entity_type) => String.t(),
          required(:label) => String.t(),
          optional(:subtitle) => String.t(),
          optional(:badges) => [String.t()]
        }

  @callback search(query :: String.t(), limit :: pos_integer()) :: [summary()]
  @callback fetch_many(ids :: [String.t()]) :: %{optional(String.t()) => summary()}
  @callback fetch_one(id :: String.t()) :: term() | nil
  @callback attributes(record :: term()) :: %{optional(String.t() | atom()) => term()}
  @callback attribute_definitions() :: [{String.t(), String.t(), [String.t()]}]
  @callback id(record :: term()) :: String.t()

  @optional_callbacks attribute_definitions: 0, id: 1

  def rule_field_options do
    Config.entities()
    |> Enum.flat_map(&entity_attribute_definitions/1)
    |> Enum.map(fn {key, label, _hints} -> {label, key} end)
  end

  def valid_rule_fields do
    Config.entities()
    |> Enum.flat_map(&entity_attribute_definitions/1)
    |> Enum.map(fn {key, _label, _hints} -> key end)
  end

  defp entity_attribute_definitions(%{mode: :schema, attributes: attrs}) do
    Enum.map(attrs, fn a -> {a.key, a.label, a.hints} end)
  end

  defp entity_attribute_definitions(%{mode: :module, module: mod}) do
    if function_exported?(mod, :attribute_definitions, 0) do
      mod.attribute_definitions()
    else
      []
    end
  end

  def search(entity_type, query \\ "", limit \\ 10) do
    case Config.entity_by_type(entity_type) do
      nil ->
        []

      %{mode: :module, module: mod, type: type} ->
        query
        |> to_string()
        |> String.trim()
        |> mod.search(limit)
        |> Enum.map(&normalize_summary(type, &1))

      %{mode: :schema} = spec ->
        search_schema(spec, query, limit, false)
    end
  end

  @doc """
  Fuzzy-searches a single entity type using subsequence matching (`"alce"`
  matches `"alice@example.com"`) and ranks results by match tightness.
  """
  def fuzzy_search(entity_type, query \\ "", limit \\ 10) do
    trimmed = query |> to_string() |> String.trim()

    case Config.entity_by_type(entity_type) do
      nil ->
        []

      %{mode: :module, module: mod, type: type} ->
        raw =
          case mod.search(trimmed, max(limit * 2, 10)) do
            [] when trimmed != "" -> mod.search("", 50)
            list -> list
          end

        raw
        |> Enum.map(&normalize_summary(type, &1))
        |> rank_fuzzy(trimmed, limit)

      %{mode: :schema} = spec ->
        spec
        |> search_schema(trimmed, max(limit * 4, 24), true)
        |> rank_fuzzy(trimmed, limit)
    end
  end

  @doc """
  Fuzzy-searches across all configured entities simultaneously and returns a
  single ranked list of summaries (each tagged with `:entity_singular`).
  """
  def search_all(query \\ "", limit \\ 12) do
    trimmed = query |> to_string() |> String.trim()
    entities = Config.entities()

    per_type =
      case length(entities) do
        0 -> 0
        n -> max(div(limit, n) + 3, 6)
      end

    entities
    |> Enum.flat_map(fn entity ->
      entity.type
      |> fuzzy_search(trimmed, per_type)
      |> Enum.map(&Map.put(&1, :entity_singular, entity.singular))
    end)
    |> rank_fuzzy(trimmed, limit)
  end

  defp search_schema(spec, query, limit, fuzzy?) do
    repo = Config.repo()
    trimmed = query |> to_string() |> String.trim()

    base =
      from(r in spec.schema, limit: ^limit)
      |> apply_order_by(spec.order_by)

    q =
      if trimmed == "" do
        base
      else
        where_dyn = build_search_dynamic(spec, trimmed, fuzzy?)
        from(r in base, where: ^where_dyn)
      end

    q
    |> repo.all()
    |> Enum.map(&format_schema_summary(spec, &1))
  end

  defp build_search_dynamic(spec, trimmed, fuzzy?) do
    pattern =
      if fuzzy? do
        fuzzy_like_pattern(trimmed)
      else
        "%#{escape_like(trimmed)}%"
      end

    text_dyn =
      Enum.reduce(spec.search, nil, fn field, acc ->
        cond_dyn = dynamic([r], ilike(field(r, ^field), ^pattern))
        if is_nil(acc), do: cond_dyn, else: dynamic([r], ^acc or ^cond_dyn)
      end)

    pk_dyn =
      case cast_pk(trimmed, spec.pk_type) do
        {:ok, cast_val} -> dynamic([r], field(r, ^spec.pk) == ^cast_val)
        :error -> nil
      end

    case {text_dyn, pk_dyn} do
      {nil, nil} -> dynamic(false)
      {d, nil} -> d
      {nil, d} -> d
      {d1, d2} -> dynamic([r], ^d1 or ^d2)
    end
  end

  defp fuzzy_like_pattern(trimmed) do
    compact = String.replace(trimmed, ~r/\s+/, "")

    if String.length(compact) > 10 do
      "%#{escape_like(trimmed)}%"
    else
      compact
      |> String.graphemes()
      |> Enum.map(&escape_like/1)
      |> Enum.join("%")
      |> then(&"%#{&1}%")
    end
  end

  defp rank_fuzzy(items, "", limit), do: Enum.take(items, limit)

  defp rank_fuzzy(items, query, limit) do
    q = String.downcase(query)

    items
    |> Enum.map(fn item ->
      label_score = fuzzy_score(q, String.downcase(item.label || ""))
      id_score = if String.downcase(item.id || "") == q, do: 1_000, else: 0
      {max(label_score, id_score), item}
    end)
    |> Enum.filter(fn {score, _} -> score > 0 end)
    |> Enum.sort_by(fn {score, item} -> {-score, String.downcase(item.label || "")} end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 1))
  end

  @doc false
  def fuzzy_score("", _text), do: 1

  def fuzzy_score(query, text) when is_binary(query) and is_binary(text) do
    cond do
      text == query ->
        1_000

      String.starts_with?(text, query) ->
        600 - min(String.length(text) - String.length(query), 100)

      true ->
        case :binary.match(text, query) do
          {pos, _len} ->
            350 - min(pos * 2, 150)

          :nomatch ->
            subsequence_score(String.graphemes(query), String.graphemes(text), 0, nil, 0)
        end
    end
  end

  defp subsequence_score([], _text, _idx, first, last) when is_integer(first) do
    span = max(last - first, 0)
    max(10, 180 - span * 3 - first)
  end

  defp subsequence_score([], _text, _idx, _first, _last), do: 0
  defp subsequence_score(_q, [], _idx, _first, _last), do: 0

  defp subsequence_score([qc | qrest], [tc | trest], idx, first, _last) when qc == tc do
    subsequence_score(qrest, trest, idx + 1, first || idx, idx)
  end

  defp subsequence_score(q, [_tc | trest], idx, first, last) do
    subsequence_score(q, trest, idx + 1, first, last)
  end

  defp apply_order_by(query, []), do: query
  defp apply_order_by(query, order_by), do: from(r in query, order_by: ^order_by)

  def fetch_many(_entity_type, []), do: %{}

  def fetch_many(entity_type, ids) when is_list(ids) do
    unique_ids = ids |> Enum.map(&to_string/1) |> Enum.uniq()

    case Config.entity_by_type(entity_type) do
      nil ->
        %{}

      %{mode: :module, module: mod, type: type} ->
        mod.fetch_many(unique_ids)
        |> Map.new(fn {id, summary} ->
          {to_string(id), normalize_summary(type, Map.put_new(summary, :id, to_string(id)))}
        end)

      %{mode: :schema} = spec ->
        cast_ids =
          unique_ids
          |> Enum.flat_map(fn raw ->
            case cast_pk(raw, spec.pk_type) do
              {:ok, val} -> [val]
              :error -> []
            end
          end)

        if cast_ids == [] do
          %{}
        else
          from(r in spec.schema, where: field(r, ^spec.pk) in ^cast_ids)
          |> Config.repo().all()
          |> Map.new(fn record ->
            summary = format_schema_summary(spec, record)
            {summary.id, summary}
          end)
        end
    end
  end

  def fetch_one(entity_type, id) when is_binary(id) do
    case Config.entity_by_type(entity_type) do
      nil ->
        nil

      %{mode: :module, module: mod} ->
        mod.fetch_one(id)

      %{mode: :schema} = spec ->
        case cast_pk(id, spec.pk_type) do
          {:ok, cast_val} ->
            Config.repo().get_by(spec.schema, [{spec.pk, cast_val}])

          :error ->
            nil
        end
    end
  end

  def fetch_one(_, _), do: nil

  def fetch_records_many(_entity_type, []), do: %{}

  def fetch_records_many(entity_type, ids) when is_list(ids) do
    unique_ids = ids |> Enum.map(&to_string/1) |> Enum.uniq()

    case Config.entity_by_type(entity_type) do
      nil ->
        %{}

      %{mode: :module, module: mod} ->
        Enum.reduce(unique_ids, %{}, fn id, acc ->
          case mod.fetch_one(id) do
            nil -> acc
            rec -> Map.put(acc, id, rec)
          end
        end)

      %{mode: :schema} = spec ->
        cast_ids =
          unique_ids
          |> Enum.flat_map(fn raw ->
            case cast_pk(raw, spec.pk_type) do
              {:ok, val} -> [val]
              :error -> []
            end
          end)

        if cast_ids == [] do
          %{}
        else
          from(r in spec.schema, where: field(r, ^spec.pk) in ^cast_ids)
          |> Config.repo().all()
          |> Map.new(fn record ->
            {record |> Map.get(spec.pk) |> to_string(), record}
          end)
        end
    end
  end

  def summarize(entity_type, record) do
    case Config.entity_by_type(entity_type) do
      %{mode: :schema} = spec ->
        format_schema_summary(spec, record)

      %{mode: :module, type: type} ->
        id = record_id(entity_type, record)

        case fetch_many(type, [id]) do
          %{^id => summary} -> summary
          _ -> missing_summary(type, id)
        end

      nil ->
        missing_summary(to_string(entity_type), to_string(Map.get(record, :id, "")))
    end
  end

  def missing_summary(type, id) do
    short =
      if String.length(id) > 12 do
        String.slice(id, 0, 8) <> "…"
      else
        id
      end

    %{
      id: id,
      entity_type: type,
      label: "#{type}:#{short}",
      subtitle: "",
      badges: []
    }
  end

  def record_id(entity_type, record) do
    case Config.entity_by_type(entity_type) do
      %{mode: :schema, pk: pk} ->
        record |> Map.get(pk) |> to_string()

      %{mode: :module, module: mod} ->
        if function_exported?(mod, :id, 1) do
          record |> mod.id() |> to_string()
        else
          record |> Map.get(:id) |> to_string()
        end

      nil ->
        record |> Map.get(:id) |> to_string()
    end
  end

  def resolve_struct(%{__struct__: mod} = record) do
    case Config.entity_by_schema(mod) do
      %{type: type, pk: pk} ->
        case Map.get(record, pk) do
          nil -> :error
          val -> {:ok, type, to_string(val), record}
        end

      nil ->
        :error
    end
  end

  def resolve_struct(_), do: :error

  def extract_attribute(entity_type, attr_name, record) when is_binary(attr_name) do
    case Config.entity_by_type(entity_type) do
      %{mode: :schema, attributes: attrs} ->
        case Enum.find(attrs, &(Atom.to_string(&1.field) == attr_name)) do
          %{field: field_atom} ->
            {:ok, stringify_value(Map.get(record, field_atom))}

          nil ->
            :forbidden_attribute
        end

      %{mode: :module, module: mod} ->
        attrs_map = mod.attributes(record) || %{}

        val =
          if Map.has_key?(attrs_map, attr_name) do
            Map.get(attrs_map, attr_name)
          else
            Enum.find_value(attrs_map, fn {k, v} ->
              if to_string(k) == attr_name, do: v, else: nil
            end)
          end

        {:ok, stringify_value(val)}

      nil ->
        :entity_missing
    end
  end

  def related_context(entity_type, record) do
    case Config.entity_by_type(entity_type) do
      %{related: fun} when is_function(fun, 1) ->
        fun.(record) || []

      %{related: {mod, fun}} ->
        apply(mod, fun, [record]) || []

      %{related: mapping} when is_list(mapping) ->
        Enum.flat_map(mapping, fn {ctx_key, field_atom} ->
          case Map.get(record, field_atom) do
            nil -> []
            val -> [{ctx_key, val}]
          end
        end)

      _ ->
        []
    end
  end

  @doc """
  Preloads and summarizes associated configured entities for `record`
  (e.g. a User's `default_team` and `teams`, or a Team's `users`).
  """
  def related_entities(entity_type, record) do
    case Config.entity_by_type(entity_type) do
      %{mode: :schema, schema: schema, related_assocs: assocs}
      when is_list(assocs) and assocs != [] ->
        preload_specs =
          Enum.map(assocs, fn {assoc_name, _target_type} ->
            case schema.__schema__(:association, assoc_name) do
              %Ecto.Association.Has{related: related_schema} ->
                {assoc_name, from(r in related_schema, limit: 25)}

              _ ->
                assoc_name
            end
          end)

        loaded = Config.repo().preload(record, preload_specs)

        assocs
        |> Enum.flat_map(fn {assoc_name, target_type} ->
          loaded
          |> Map.get(assoc_name)
          |> List.wrap()
          |> Enum.reject(&is_nil/1)
          |> Enum.take(25)
          |> Enum.map(fn related_rec ->
            summarize(target_type, related_rec)
            |> Map.put(:relation, Atom.to_string(assoc_name))
          end)
        end)
        |> Enum.uniq_by(fn r -> {r.entity_type, r.id} end)

      _ ->
        []
    end
  end

  defp format_schema_summary(spec, record) do
    id = record |> Map.get(spec.pk) |> to_string()

    label =
      case spec.label do
        fun when is_function(fun, 1) -> to_string(fun.(record))
        field when is_atom(field) -> record |> Map.get(field) |> to_string()
      end

    badges =
      spec.badges
      |> Enum.flat_map(fn
        fun when is_function(fun, 1) ->
          List.wrap(fun.(record))

        field when is_atom(field) ->
          case Map.get(record, field) do
            nil -> []
            "" -> []
            false -> []
            :user -> []
            :active -> []
            :standard -> []
            val -> [to_string(val)]
          end
      end)
      |> Enum.reject(&(&1 == ""))

    %{
      id: id,
      entity_type: spec.type,
      label: label,
      subtitle: Enum.join(badges, " · "),
      badges: badges
    }
  end

  defp normalize_summary(type, summary) when is_map(summary) do
    badges = Map.get(summary, :badges, [])

    %{
      id: to_string(Map.fetch!(summary, :id)),
      entity_type: type,
      label: to_string(Map.get(summary, :label, Map.fetch!(summary, :id))),
      subtitle: Map.get(summary, :subtitle) || Enum.join(badges, " · "),
      badges: badges
    }
  end

  defp cast_pk(raw, type) when type in [:binary_id, Ecto.UUID] do
    Ecto.UUID.cast(to_string(raw))
  end

  defp cast_pk(raw, type) when type in [:id, :integer] do
    case Integer.parse(to_string(raw)) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp cast_pk(raw, _other), do: {:ok, to_string(raw)}

  defp stringify_value(nil), do: ""
  defp stringify_value(val) when is_atom(val), do: Atom.to_string(val)
  defp stringify_value(val), do: to_string(val)

  defp escape_like(str) do
    str
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end
end
