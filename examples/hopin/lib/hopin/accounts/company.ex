defmodule Hopin.Accounts.Company do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "companies" do
    field :name, :string
    field :slug, :string
    field :plan, :string, default: "business"
    field :status, :string, default: "active"

    has_many :riders, Hopin.Accounts.Rider

    timestamps(type: :utc_datetime)
  end

  def changeset(company, attrs) do
    company
    |> cast(attrs, [:name, :slug, :plan, :status])
    |> validate_required([:name, :slug, :plan, :status])
    |> unique_constraint(:slug)
  end
end
