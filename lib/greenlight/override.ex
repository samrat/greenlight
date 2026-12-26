defmodule Greenlight.Override do
  @moduledoc """
  Explicit per-entity Allow (`enabled: true`) or Deny (`enabled: false`)
  override for a feature flag.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @entity_type_regex ~r/^[a-z][a-z0-9_]*$/

  schema "feature_flag_overrides" do
    field :entity_type, :string
    field :entity_id, :string
    field :enabled, :boolean
    field :payload, Greenlight.Types.JSON
    field :note, :string
    field :updated_by, :string

    belongs_to :flag, Greenlight.Flag

    timestamps(type: :utc_datetime)
  end

  def changeset(override, attrs) do
    override
    |> cast(attrs, [:flag_id, :entity_type, :entity_id, :enabled, :payload, :note, :updated_by])
    |> normalize_entity_type()
    |> normalize_entity_id()
    |> normalize_string(:note)
    |> normalize_string(:updated_by)
    |> validate_required([:flag_id, :entity_type, :entity_id, :enabled])
    |> validate_format(:entity_type, @entity_type_regex,
      message:
        "must start with a lowercase letter and use only lowercase letters, numbers, and underscores"
    )
    |> validate_length(:entity_type, min: 1, max: 64)
    |> validate_length(:entity_id, min: 1, max: 255)
    |> validate_length(:note, max: 200)
    |> validate_length(:updated_by, max: 200)
    |> foreign_key_constraint(:flag_id)
    |> unique_constraint([:flag_id, :entity_type, :entity_id],
      name: :feature_flag_overrides_flag_entity_idx
    )
  end

  defp normalize_entity_type(changeset) do
    case get_change(changeset, :entity_type) do
      val when is_atom(val) and not is_nil(val) ->
        put_change(changeset, :entity_type, Atom.to_string(val))

      val when is_binary(val) ->
        put_change(changeset, :entity_type, val |> String.trim() |> String.downcase())

      _ ->
        changeset
    end
  end

  defp normalize_entity_id(changeset) do
    case get_change(changeset, :entity_id) do
      nil -> changeset
      val -> put_change(changeset, :entity_id, val |> to_string() |> String.trim())
    end
  end

  defp normalize_string(changeset, field) do
    case get_change(changeset, field) do
      "" -> put_change(changeset, field, nil)
      val when is_binary(val) -> put_change(changeset, field, String.trim(val))
      _ -> changeset
    end
  end
end
