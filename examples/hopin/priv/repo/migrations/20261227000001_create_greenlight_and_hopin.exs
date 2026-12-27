defmodule Hopin.Repo.Migrations.CreateGreenlightAndHopin do
  use Ecto.Migration

  def up do
    Greenlight.Migration.up()

    create table(:cities, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :slug, :string, null: false
      add :tier, :string, null: false, default: "flagship"
      add :status, :string, null: false, default: "active"
      add :region, :string, null: false, default: "us_west"
      add :currency_symbol, :string, null: false, default: "$"
      add :base_fare_cents, :integer, null: false, default: 450
      add :per_km_cents, :integer, null: false, default: 195

      timestamps(type: :utc_datetime)
    end

    create unique_index(:cities, [:slug])

    create table(:riders, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :email, :string, null: false
      add :tier, :string, null: false, default: "standard"
      add :status, :string, null: false, default: "active"
      add :rides_count, :integer, null: false, default: 0
      add :rating, :float, null: false, default: 4.9
      add :home_city_id, references(:cities, type: :binary_id, on_delete: :nilify_all)

      timestamps(type: :utc_datetime)
    end

    create unique_index(:riders, [:email])
    create index(:riders, [:home_city_id])
  end

  def down do
    drop table(:riders)
    drop table(:cities)
    Greenlight.Migration.down()
  end
end
