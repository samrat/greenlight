defmodule Hopin.Accounts.Rider do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "riders" do
    field :name, :string
    field :email, :string
    field :tier, :string, default: "standard"
    field :status, :string, default: "active"
    field :rides_count, :integer, default: 0
    field :rating, :float, default: 4.9

    belongs_to :company, Hopin.Accounts.Company
    belongs_to :home_city, Hopin.Markets.City

    timestamps(type: :utc_datetime)
  end

  def changeset(rider, attrs) do
    rider
    |> cast(attrs, [
      :name,
      :email,
      :tier,
      :status,
      :rides_count,
      :rating,
      :company_id,
      :home_city_id
    ])
    |> validate_required([:name, :email, :tier, :status])
    |> unique_constraint(:email)
  end
end
