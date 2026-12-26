defmodule Greenlight.Types.JSON do
  @moduledoc """
  Custom `Ecto.Type` for arbitrary JSON values (`map`, `list`, `string`,
  `number`, `boolean`, or `nil`) stored in a Postgres `jsonb` column.
  """

  use Ecto.Type

  @max_bytes 16_384

  def max_bytes, do: @max_bytes

  @impl true
  def type, do: :map

  @impl true
  def cast(nil), do: {:ok, nil}

  def cast(value)
      when is_map(value) or is_list(value) or is_binary(value) or is_number(value) or
             is_boolean(value) do
    case Jason.encode(value) do
      {:ok, encoded} when byte_size(encoded) <= @max_bytes ->
        case Jason.decode(encoded) do
          {:ok, decoded} -> {:ok, decoded}
          _ -> :error
        end

      {:ok, _too_large} ->
        {:error, message: "payload exceeds maximum size of #{@max_bytes} bytes"}

      _ ->
        :error
    end
  end

  def cast(_), do: :error

  @impl true
  def load(value), do: {:ok, value}

  @impl true
  def dump(value), do: {:ok, value}
end
