defmodule Greenlight.Flag do
  @moduledoc """
  Ecto schema for a feature flag definition.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Greenlight.{Config, Entity}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @valid_rule_ops ~w(equals not_equals ends_with starts_with contains in)
  @key_regex ~r/^[a-z][a-z0-9_]*$/
  @rule_field_regex ~r/^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$/

  schema "feature_flags" do
    field :key, :string
    field :description, :string, default: ""
    field :enabled, :boolean, default: false
    field :rollout_percentage, :integer, default: 0
    field :rollout_by, :string, default: ""
    field :rules, {:array, :map}, default: []
    field :segment_keys, {:array, :string}, default: []
    field :payload, Greenlight.Types.JSON
    field :eval_total, :integer, default: 0
    field :eval_true_count, :integer, default: 0
    field :eval_false_count, :integer, default: 0
    field :last_evaluated_at, :utc_datetime

    has_many :overrides, Greenlight.Override, foreign_key: :flag_id

    timestamps(type: :utc_datetime)
  end

  def valid_rule_ops, do: @valid_rule_ops

  def changeset(flag, attrs) do
    flag
    |> cast(attrs, [
      :key,
      :description,
      :enabled,
      :rollout_percentage,
      :rollout_by,
      :rules,
      :segment_keys,
      :payload
    ])
    |> normalize_key()
    |> normalize_description()
    |> normalize_rollout_by()
    |> normalize_segment_keys()
    |> normalize_rules()
    |> validate_required([:key, :enabled, :rollout_percentage, :rollout_by])
    |> validate_length(:key, min: 2, max: 64)
    |> validate_format(:key, @key_regex,
      message:
        "must start with a lowercase letter and use only lowercase letters, numbers, and underscores"
    )
    |> validate_length(:description, max: 500)
    |> validate_number(:rollout_percentage,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100
    )
    |> validate_inclusion(:rollout_by, Config.valid_rollout_by())
    |> validate_rules()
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

  defp normalize_description(changeset) do
    case get_change(changeset, :description) do
      nil -> changeset
      desc when is_binary(desc) -> put_change(changeset, :description, String.trim(desc))
      _ -> changeset
    end
  end

  defp normalize_rollout_by(changeset) do
    current = get_field(changeset, :rollout_by)

    cond do
      current in [nil, ""] ->
        put_change(changeset, :rollout_by, Config.default_rollout_by())

      is_atom(current) ->
        put_change(changeset, :rollout_by, Atom.to_string(current))

      is_binary(current) ->
        put_change(changeset, :rollout_by, current |> String.trim() |> String.downcase())

      true ->
        changeset
    end
  end

  defp normalize_segment_keys(changeset) do
    case fetch_change(changeset, :segment_keys) do
      :error ->
        changeset

      {:ok, nil} ->
        put_change(changeset, :segment_keys, [])

      {:ok, keys} when is_list(keys) ->
        normalized =
          keys
          |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        put_change(changeset, :segment_keys, normalized)

      _ ->
        changeset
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

  defp validate_rules(changeset) do
    valid_fields = Entity.valid_rule_fields()

    validate_change(changeset, :rules, fn :rules, rules ->
      cond do
        not is_list(rules) ->
          [rules: "must be a list"]

        length(rules) > 50 ->
          [rules: "cannot exceed 50 targeting rules"]

        true ->
          rules
          |> Enum.with_index(1)
          |> Enum.flat_map(fn {rule, idx} -> validate_single_rule(rule, idx, valid_fields) end)
      end
    end)
  end

  defp validate_single_rule(
         %{"field" => field, "op" => op, "value" => value},
         idx,
         valid_fields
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
      if op in @valid_rule_ops,
        do: errors,
        else: [{:rules, "rule ##{idx} has invalid operator #{inspect(op)}"} | errors]

    errors =
      if is_binary(value) and value != "",
        do: errors,
        else: [{:rules, "rule ##{idx} must have a non-empty value"} | errors]

    Enum.reverse(errors)
  end

  defp validate_single_rule(_other, idx, _valid_fields) do
    [rules: "rule ##{idx} is malformed"]
  end
end
