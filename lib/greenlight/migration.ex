defmodule Greenlight.Migration do
  @moduledoc """
  Versioned Ecto migrations for `Greenlight`.

  Fresh installation (runs all versions up to latest):

      defmodule MyApp.Repo.Migrations.CreateGreenlight do
        use Ecto.Migration

        def up, do: Greenlight.Migration.up()
        def down, do: Greenlight.Migration.down()
      end

  Upgrading an existing installation to v2 (adds reusable segments):

      defmodule MyApp.Repo.Migrations.UpgradeGreenlightToV2 do
        use Ecto.Migration

        def up, do: Greenlight.Migration.up(version: 2)
        def down, do: Greenlight.Migration.down(version: 2)
      end
  """

  use Ecto.Migration

  @latest_version 4

  def up(opts \\ []) do
    version = Keyword.get(opts, :version, :all)

    case version do
      :all ->
        up_v1(opts)
        up_v2()
        up_v3()
        up_v4()

      1 ->
        up_v1(opts)

      2 ->
        up_v2()

      3 ->
        up_v3()

      4 ->
        up_v4()
    end
  end

  def down(opts \\ []) do
    version = Keyword.get(opts, :version, :all)

    case version do
      :all ->
        down_v4()
        down_v3()
        down_v2()
        down_v1()

      4 ->
        down_v4()

      3 ->
        down_v3()

      2 ->
        down_v2()

      1 ->
        down_v1()
    end
  end

  def latest_version, do: @latest_version

  defp up_v1(opts) do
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

  defp up_v2 do
    create_if_not_exists table(:feature_flag_segments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :key, :string, null: false
      add :name, :string, null: false
      add :description, :string, null: false, default: ""
      add :rules, :jsonb, null: false, default: fragment("'[]'::jsonb")
      add :members, :jsonb, null: false, default: fragment("'[]'::jsonb")

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists unique_index(:feature_flag_segments, [:key])

    execute("""
    ALTER TABLE feature_flags
    ADD COLUMN IF NOT EXISTS segment_keys text[] NOT NULL DEFAULT '{}'
    """)
  end

  defp up_v3 do
    execute("""
    ALTER TABLE feature_flags
      ADD COLUMN IF NOT EXISTS eval_total bigint NOT NULL DEFAULT 0,
      ADD COLUMN IF NOT EXISTS eval_true_count bigint NOT NULL DEFAULT 0,
      ADD COLUMN IF NOT EXISTS eval_false_count bigint NOT NULL DEFAULT 0,
      ADD COLUMN IF NOT EXISTS last_evaluated_at timestamp(0) without time zone
    """)
  end

  defp up_v4 do
    create_if_not_exists table(:feature_flag_mcp_tokens, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :label, :string, null: false
      add :token_prefix, :string, null: false
      add :token_hash, :string, null: false
      add :permissions, {:array, :string}, null: false, default: fragment("ARRAY['read']::text[]")
      add :allowed_flags, {:array, :string}, null: false, default: fragment("'{}'::text[]")
      add :expires_at, :utc_datetime, null: false
      add :revoked_at, :utc_datetime
      add :last_used_at, :utc_datetime
      add :created_by, :string

      timestamps(type: :utc_datetime)
    end

    create_if_not_exists unique_index(:feature_flag_mcp_tokens, [:token_hash])
    create_if_not_exists index(:feature_flag_mcp_tokens, [:expires_at])
  end

  defp down_v4 do
    drop_if_exists table(:feature_flag_mcp_tokens)
  end

  defp down_v3 do
    execute("""
    ALTER TABLE feature_flags
      DROP COLUMN IF EXISTS last_evaluated_at,
      DROP COLUMN IF EXISTS eval_false_count,
      DROP COLUMN IF EXISTS eval_true_count,
      DROP COLUMN IF EXISTS eval_total
    """)
  end

  defp down_v2 do
    execute("ALTER TABLE feature_flags DROP COLUMN IF EXISTS segment_keys")
    drop_if_exists table(:feature_flag_segments)
  end

  defp down_v1 do
    drop_if_exists table(:feature_flag_overrides)
    drop_if_exists table(:feature_flags)
  end
end
