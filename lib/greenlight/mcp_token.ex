defmodule Greenlight.MCPToken do
  @moduledoc """
  Time-bounded, flag-scoped MCP agent lease.

  Stores only the SHA-256 hash of the token (never the raw secret), its allowed
  permission tiers (`"read"`, `"write"`, `"admin"`), optional flag scope
  (`allowed_flags`, where `[]` means all flags), `expires_at`, and `revoked_at`
  for instant 1-click revocation.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @valid_permissions ~w(read write admin)

  schema "feature_flag_mcp_tokens" do
    field :label, :string
    field :token_prefix, :string
    field :token_hash, :string
    field :permissions, {:array, :string}, default: ["read"]
    field :allowed_flags, {:array, :string}, default: []
    field :expires_at, :utc_datetime
    field :revoked_at, :utc_datetime
    field :last_used_at, :utc_datetime
    field :created_by, :string

    timestamps(type: :utc_datetime)
  end

  def valid_permissions, do: @valid_permissions

  def changeset(token, attrs) do
    attrs = stringify_list_attrs(attrs)

    token
    |> cast(attrs, [
      :label,
      :token_prefix,
      :token_hash,
      :permissions,
      :allowed_flags,
      :expires_at,
      :revoked_at,
      :last_used_at,
      :created_by
    ])
    |> normalize_label()
    |> normalize_permissions()
    |> normalize_allowed_flags()
    |> validate_required([:label, :token_prefix, :token_hash, :permissions, :expires_at])
    |> validate_length(:label, min: 1, max: 100)
    |> validate_permissions()
    |> unique_constraint(:token_hash)
  end

  defp stringify_list_attrs(attrs) when is_map(attrs) do
    attrs
    |> stringify_list_key(:permissions)
    |> stringify_list_key("permissions")
    |> stringify_list_key(:allowed_flags)
    |> stringify_list_key("allowed_flags")
  end

  defp stringify_list_attrs(attrs), do: attrs

  defp stringify_list_key(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, list} when is_list(list) ->
        Map.put(attrs, key, Enum.map(list, &to_string/1))

      _ ->
        attrs
    end
  end

  def active?(%__MODULE__{revoked_at: revoked_at, expires_at: expires_at}, now \\ DateTime.utc_now()) do
    is_nil(revoked_at) and DateTime.compare(now, expires_at) == :lt
  end

  def status(%__MODULE__{revoked_at: revoked_at}, _now) when not is_nil(revoked_at), do: :revoked

  def status(%__MODULE__{expires_at: expires_at}, now) do
    if DateTime.compare(now, expires_at) == :lt, do: :active, else: :expired
  end

  defp normalize_label(changeset) do
    case get_change(changeset, :label) do
      val when is_binary(val) -> put_change(changeset, :label, String.trim(val))
      _ -> changeset
    end
  end

  defp normalize_permissions(changeset) do
    case fetch_change(changeset, :permissions) do
      :error ->
        changeset

      {:ok, perms} when is_list(perms) ->
        normalized =
          perms
          |> Enum.map(fn
            "overrides" -> "write"
            :overrides -> "write"
            p -> p |> to_string() |> String.trim() |> String.downcase()
          end)
          |> Enum.reject(&(&1 == ""))
          |> then(fn list -> if "read" in list, do: list, else: ["read" | list] end)
          |> Enum.uniq()

        put_change(changeset, :permissions, normalized)

      _ ->
        changeset
    end
  end

  defp normalize_allowed_flags(changeset) do
    case fetch_change(changeset, :allowed_flags) do
      :error ->
        changeset

      {:ok, nil} ->
        put_change(changeset, :allowed_flags, [])

      {:ok, flags} when is_list(flags) ->
        normalized =
          flags
          |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        put_change(changeset, :allowed_flags, normalized)

      _ ->
        changeset
    end
  end

  defp validate_permissions(changeset) do
    validate_change(changeset, :permissions, fn :permissions, perms ->
      invalid = Enum.reject(perms, &(&1 in @valid_permissions))

      cond do
        perms == [] -> [permissions: "must include at least one permission"]
        invalid != [] -> [permissions: "contains invalid permissions: #{Enum.join(invalid, ", ")}"]
        true -> []
      end
    end)
  end
end
