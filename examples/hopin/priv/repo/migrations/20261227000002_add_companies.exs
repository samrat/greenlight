defmodule Hopin.Repo.Migrations.AddCompanies do
  use Ecto.Migration

  def change do
    create table(:companies, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :slug, :string, null: false
      add :plan, :string, null: false, default: "business"
      add :status, :string, null: false, default: "active"

      timestamps(type: :utc_datetime)
    end

    create unique_index(:companies, [:slug])

    alter table(:riders) do
      add :company_id, references(:companies, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:riders, [:company_id])
  end
end
