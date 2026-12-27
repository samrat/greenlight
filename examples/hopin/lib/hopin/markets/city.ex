defmodule Hopin.Markets.City do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "cities" do
    field :name, :string
    field :slug, :string
    field :tier, :string, default: "flagship"
    field :status, :string, default: "active"
    field :region, :string, default: "us_west"
    field :currency_symbol, :string, default: "$"
    field :base_fare_cents, :integer, default: 450
    field :per_km_cents, :integer, default: 195

    has_many :riders, Hopin.Accounts.Rider, foreign_key: :home_city_id

    timestamps(type: :utc_datetime)
  end

  def changeset(city, attrs) do
    city
    |> cast(attrs, [
      :name,
      :slug,
      :tier,
      :status,
      :region,
      :currency_symbol,
      :base_fare_cents,
      :per_km_cents
    ])
    |> validate_required([:name, :slug, :tier, :status, :region])
    |> unique_constraint(:slug)
  end
end
