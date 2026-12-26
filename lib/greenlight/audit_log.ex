defmodule Greenlight.AuditLog do
  @moduledoc """
  Immutable audit trail entry for every feature flag mutation, storing full
  `before_state` and `after_state` JSON snapshots to enable 1-click atomic
  rollbacks.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "feature_flag_audit_logs" do
    field :seq, :integer, read_after_writes: true
    field :flag_key, :string
    field :action, :string
    field :actor, :string, default: "system"
    field :summary, :string, default: ""
    field :before_state, :map
    field :after_state, :map

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def changeset(entry, attrs) do
    entry
    |> cast(attrs, [:flag_key, :action, :actor, :summary, :before_state, :after_state])
    |> normalize_actor()
    |> validate_required([:flag_key, :action, :actor])
    |> validate_length(:flag_key, min: 1, max: 64)
    |> validate_length(:action, min: 1, max: 64)
    |> validate_length(:actor, min: 1, max: 200)
    |> validate_length(:summary, max: 500)
  end

  defp normalize_actor(changeset) do
    case get_field(changeset, :actor) do
      val when is_binary(val) ->
        trimmed = String.trim(val)
        put_change(changeset, :actor, if(trimmed == "", do: "system", else: trimmed))

      _ ->
        put_change(changeset, :actor, "system")
    end
  end
end
