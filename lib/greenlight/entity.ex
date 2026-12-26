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
        search_schema(spec, query, limit)
    end
  end

  defp search_schema(spec, query, limit) do
    repo = Config.repo()
    trimmed = query |> to_string() |> String.trim()

    base =
      from(r in spec.schema, limit: ^limit)
      |> apply_order_by(spec.order_by)

    q =
      if trimmed == "" do
        base
      else
        where_dyn = build_search_dynamic(spec, trimmed)
        from(r in base, where: ^where_dyn)
      end

    q
    |> repo.all()
    |> Enum.map(&format_schema_summary(spec, &1))
  end

  defp build_search_dynamic(spec, trimmed) do
    pattern = "%#{escape_like(trimmed)}%"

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
            val =
              Enum.find_value(Map.from_struct(record), fn {k, v} ->
                if Atom.to_string(k) == attr_name, do: v, else: nil
              end)

            {:ok, stringify_value(val)}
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
