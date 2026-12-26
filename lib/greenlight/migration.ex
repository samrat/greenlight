defmodule Greenlight.Migration do
  @moduledoc """
  Versioned Ecto migrations for `Greenlight`.

  Usage inside an application migration:

      defmodule MyApp.Repo.Migrations.CreateGreenlight do
        use Ecto.Migration

        def up, do: Greenlight.Migration.up()
        def down, do: Greenlight.Migration.down()
      end

  Pass `migrate_fun_with_flags: true` to `up/1` to copy existing boolean and
  actor toggles from `fun_with_flags_toggles` without dropping the legacy table.
  """

  use Ecto.Migration

  def up(opts \\ []) do
    create_if_not_exists table(:feature_flags, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key, :string, null: false
      add :description, :string, null: false, default: ""
      add :enabled, :boolean, null: false, default: false
      add :rollout_percentage, :integer, null: false, default: 0
      add :rollout_by, :string, null: false, default: ""
      add :rules, :jsonb, null: false, default: fragment("'[]'::jsonb")

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists unique_index(:feature_flags, [:key])

    create_if_not_exists table(:feature_flag_overrides, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :flag_id, references(:feature_flags, type: :binary_id, on_delete: :delete_all),
        null: false

      add :entity_type, :string, null: false
      add :entity_id, :string, null: false
      add :enabled, :boolean, null: false
      add :note, :string
      add :updated_by, :string

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists unique_index(:feature_flag_overrides, [:flag_id, :entity_type, :entity_id],
                           name: :feature_flag_overrides_flag_entity_idx
                         )

    create_if_not_exists index(:feature_flag_overrides, [:entity_type, :entity_id],
                           name: :feature_flag_overrides_entity_idx
                         )

    if Keyword.get(opts, :migrate_fun_with_flags, false) do
      execute("""
      DO $$
      BEGIN
        IF to_regclass('public.fun_with_flags_toggles') IS NOT NULL THEN
          INSERT INTO feature_flags (id, key, description, enabled, rollout_percentage, rollout_by, rules, inserted_at, updated_at)
          SELECT
            gen_random_uuid(),
            t.flag_name,
            '',
            COALESCE(BOOL_OR(t.gate_type = 'boolean' AND t.enabled), false),
            0,
            '',
            '[]'::jsonb,
            NOW(),
            NOW()
          FROM fun_with_flags_toggles t
          GROUP BY t.flag_name
          ON CONFLICT (key) DO NOTHING;

          INSERT INTO feature_flag_overrides (id, flag_id, entity_type, entity_id, enabled, inserted_at, updated_at)
          SELECT
            gen_random_uuid(),
            f.id,
            split_part(t.target, ':', 1),
            substring(t.target FROM position(':' IN t.target) + 1),
            t.enabled,
            NOW(),
            NOW()
          FROM fun_with_flags_toggles t
          JOIN feature_flags f ON f.key = t.flag_name
          WHERE t.gate_type = 'actor'
            AND position(':' IN t.target) > 1
          ON CONFLICT (flag_id, entity_type, entity_id) DO NOTHING;
        END IF;
      END $$;
      """)
    end
  end

  def down(_opts \\ []) do
    drop_if_exists table(:feature_flag_overrides)
    drop_if_exists table(:feature_flags)
  end
end
