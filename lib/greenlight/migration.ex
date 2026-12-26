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

  @latest_version 6

  def up(opts \\ []) do
    version = Keyword.get(opts, :version, :all)

    case version do
      :all ->
        up_v1(opts)
        up_v2()
        up_v3()
        up_v4()
        up_v5()
        up_v6()

      1 ->
        up_v1(opts)

      2 ->
        up_v2()

      3 ->
        up_v3()

      4 ->
        up_v4()

      5 ->
        up_v5()

      6 ->
        up_v6()
    end
  end

  def down(opts \\ []) do
    version = Keyword.get(opts, :version, :all)

    case version do
      :all ->
        down_v6()
        down_v5()
        down_v4()
        down_v3()
        down_v2()
        down_v1()

      6 ->
        down_v6()

      5 ->
        down_v5()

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

  defp up_v5 do
    execute("""
    ALTER TABLE feature_flags
      ADD COLUMN IF NOT EXISTS payload jsonb
    """)

    execute("""
    ALTER TABLE feature_flag_overrides
      ADD COLUMN IF NOT EXISTS payload jsonb
    """)

    create_if_not_exists table(:feature_flag_audit_logs, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :seq, :bigserial, null: false
      add :flag_key, :string, null: false
      add :action, :string, null: false
      add :actor, :string, null: false, default: "system"
      add :summary, :string, null: false, default: ""
      add :before_state, :jsonb
      add :after_state, :jsonb

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create_if_not_exists index(:feature_flag_audit_logs, [:flag_key, :seq])
    create_if_not_exists index(:feature_flag_audit_logs, [:seq])
  end

  defp up_v6 do
    execute("""
    ALTER TABLE feature_flag_mcp_tokens
      ADD COLUMN IF NOT EXISTS allowed_tools text[] NOT NULL DEFAULT '{}',
      ADD COLUMN IF NOT EXISTS allow_entity_search boolean NOT NULL DEFAULT true,
      ADD COLUMN IF NOT EXISTS session_id_hash text,
      ADD COLUMN IF NOT EXISTS approved_at timestamp(0) without time zone,
      ADD COLUMN IF NOT EXISTS requested_ttl_minutes integer,
      ADD COLUMN IF NOT EXISTS reason text
    """)

    execute("""
    UPDATE feature_flag_mcp_tokens
    SET approved_at = inserted_at
    WHERE approved_at IS NULL AND session_id_hash IS NULL
    """)

    create_if_not_exists index(:feature_flag_mcp_tokens, [:session_id_hash])
  end

  defp down_v6 do
    drop_if_exists index(:feature_flag_mcp_tokens, [:session_id_hash])

    execute("""
    ALTER TABLE feature_flag_mcp_tokens
      DROP COLUMN IF EXISTS reason,
      DROP COLUMN IF EXISTS requested_ttl_minutes,
      DROP COLUMN IF EXISTS approved_at,
      DROP COLUMN IF EXISTS session_id_hash,
      DROP COLUMN IF EXISTS allow_entity_search,
      DROP COLUMN IF EXISTS allowed_tools
    """)
  end

  defp down_v5 do
    drop_if_exists table(:feature_flag_audit_logs)
    execute("ALTER TABLE feature_flag_overrides DROP COLUMN IF EXISTS payload")
    execute("ALTER TABLE feature_flags DROP COLUMN IF EXISTS payload")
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
