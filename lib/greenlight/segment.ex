defmodule Greenlight.Segment do
  @moduledoc """
  Reusable audience segment combining attribute targeting rules and hand-picked
  entity members (e.g. `"internal_staff"`, `"beta_partners"`, `"enterprise_teams"`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Greenlight.{Entity, Flag}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @key_regex ~r/^[a-z][a-z0-9_]*$/
  @rule_field_regex ~r/^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$/

  schema "feature_flag_segments" do
    field :key, :string
    field :name, :string
    field :description, :string, default: ""
    field :rules, {:array, :map}, default: []
    field :members, {:array, :map}, default: []

    timestamps(type: :utc_datetime)
  end

  def changeset(segment, attrs) do
    segment
    |> cast(attrs, [:key, :name, :description, :rules, :members])
    |> normalize_key()
    |> normalize_name()
    |> normalize_description()
    |> normalize_rules()
    |> normalize_members()
    |> validate_required([:key, :name])
    |> validate_length(:key, min: 2, max: 64)
    |> validate_format(:key, @key_regex,
      message:
        "must start with a lowercase letter and use only lowercase letters, numbers, and underscores"
    )
    |> validate_length(:name, min: 1, max: 100)
    |> validate_length(:description, max: 500)
    |> validate_rules()
    |> validate_members()
    |> unique_constraint(:key)
  end

  defp normalize_key(changeset) do
    case get_change(changeset, :key) do
      key when is_binary(key) ->
        normalized =
          key
          |> String.trim()
          |> String.downcase()
          |> String.replace(~r/[\s-]+/, "_")

        put_change(changeset, :key, normalized)

      key when is_atom(key) and not is_nil(key) ->
        put_change(changeset, :key, Atom.to_string(key))

      _ ->
        changeset
    end
  end

  defp normalize_name(changeset) do
    case get_change(changeset, :name) do
      name when is_binary(name) ->
        trimmed = String.trim(name)
        if trimmed == "", do: maybe_default_name(changeset), else: put_change(changeset, :name, trimmed)

      nil ->
        maybe_default_name(changeset)

      _ ->
        changeset
    end
  end

  defp maybe_default_name(changeset) do
    case {get_field(changeset, :name), get_field(changeset, :key)} do
      {name, key} when name in [nil, ""] and is_binary(key) and key != "" ->
        human =
          key
          |> String.split("_")
          |> Enum.map_join(" ", &String.capitalize/1)

        put_change(changeset, :name, human)

      _ ->
        changeset
    end
  end

  defp normalize_description(changeset) do
    case get_change(changeset, :description) do
      nil -> changeset
      desc when is_binary(desc) -> put_change(changeset, :description, String.trim(desc))
      _ -> changeset
    end
  end

  defp normalize_rules(changeset) do
    case fetch_change(changeset, :rules) do
      :error ->
        changeset

      {:ok, nil} ->
        put_change(changeset, :rules, [])

      {:ok, rules} when is_list(rules) ->
        normalized =
          Enum.map(rules, fn
            rule when is_map(rule) ->
              %{
                "id" => Map.get(rule, "id") || Map.get(rule, :id) || Ecto.UUID.generate(),
                "field" =>
                  (Map.get(rule, "field") || Map.get(rule, :field) || "")
                  |> to_string()
                  |> String.trim(),
                "op" =>
                  (Map.get(rule, "op") || Map.get(rule, :op) || "")
                  |> to_string()
                  |> String.trim(),
                "value" =>
                  (Map.get(rule, "value") || Map.get(rule, :value) || "")
                  |> to_string()
                  |> String.trim()
              }

            other ->
              other
          end)

        put_change(changeset, :rules, normalized)

      _ ->
        changeset
    end
  end

  defp normalize_members(changeset) do
    case fetch_change(changeset, :members) do
      :error ->
        changeset

      {:ok, nil} ->
        put_change(changeset, :members, [])

      {:ok, members} when is_list(members) ->
        normalized =
          members
          |> Enum.map(fn
            m when is_map(m) ->
              %{
                "entity_type" =>
                  (Map.get(m, "entity_type") || Map.get(m, :entity_type) || "")
                  |> to_string()
                  |> String.trim()
                  |> String.downcase(),
                "entity_id" =>
                  (Map.get(m, "entity_id") || Map.get(m, :entity_id) || "")
                  |> to_string()
                  |> String.trim()
              }

            other ->
              other
          end)
          |> Enum.uniq_by(fn
            %{"entity_type" => t, "entity_id" => id} -> {t, id}
            other -> other
          end)

        put_change(changeset, :members, normalized)

      _ ->
        changeset
    end
  end

  defp validate_rules(changeset) do
    valid_fields = Entity.valid_rule_fields()
    valid_ops = Flag.valid_rule_ops()

    validate_change(changeset, :rules, fn :rules, rules ->
      cond do
        not is_list(rules) ->
          [rules: "must be a list"]

        length(rules) > 50 ->
          [rules: "cannot exceed 50 targeting rules"]

        true ->
          rules
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {rule, idx} ->
            validate_single_rule(rule, idx, valid_fields, valid_ops)
          end)
      end
    end)
  end

  defp validate_single_rule(
         %{"field" => field, "op" => op, "value" => value},
         idx,
         valid_fields,
         valid_ops
       ) do
    errors = []

    field_valid? =
      if valid_fields == [],
        do: Regex.match?(@rule_field_regex, field),
        else: field in valid_fields

    errors =
      if field_valid?,
        do: errors,
        else: [{:rules, "rule ##{idx} has invalid field #{inspect(field)}"} | errors]

    errors =
      if op in valid_ops,
        do: errors,
        else: [{:rules, "rule ##{idx} has invalid operator #{inspect(op)}"} | errors]

    errors =
      if is_binary(value) and value != "",
        do: errors,
        else: [{:rules, "rule ##{idx} must have a non-empty value"} | errors]

    Enum.reverse(errors)
  end

  defp validate_single_rule(_other, idx, _valid_fields, _valid_ops) do
    [rules: "rule ##{idx} is malformed"]
  end

  defp validate_members(changeset) do
    validate_change(changeset, :members, fn :members, members ->
      cond do
        not is_list(members) ->
          [members: "must be a list"]

        length(members) > 500 ->
          [members: "cannot exceed 500 hand-picked members"]

        true ->
          members
          |> Enum.with_index(1)
          |> Enum.flat_map(fn
            {%{"entity_type" => t, "entity_id" => id}, _idx}
            when is_binary(t) and t != "" and is_binary(id) and id != "" ->
              []

            {_, idx} ->
              [members: "member ##{idx} must include entity_type and entity_id"]
          end)
      end
    end)
  end
end
