defmodule Greenlight.Stats do
  @moduledoc """
  Lock-free ETS evaluation counters with periodic atomic delta flushing to
  Postgres so evaluation stats persist across deploys and aggregate cleanly
  across multiple nodes / Cloud Run instances.

  Hot-path `record/3` never touches the database — it performs atomic
  `:ets.update_counter/4` calls in microseconds and optionally emits
  `[:greenlight, :evaluate]` `:telemetry` events.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Greenlight.{Config, Flag}

  @table :greenlight_stats
  @stale_global_days 14
  @max_tracked_keys 1_000

  def table, do: @table

  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :set, :public, read_concurrency: true, write_concurrency: true])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Records a flag evaluation in ETS (unflushed delta) and emits
  `[:greenlight, :evaluate]` telemetry.
  """
  def record(flag_key, result, reason) when is_binary(flag_key) and is_boolean(result) do
    now = System.system_time(:second)
    result_pos = if result, do: 3, else: 4

    try do
      within_cap? =
        :ets.member(@table, flag_key) or :ets.info(@table, :size) < @max_tracked_keys

      if within_cap? do
        :ets.update_counter(
          @table,
          flag_key,
          [{2, 1}, {result_pos, 1}],
          {flag_key, 0, 0, 0, now}
        )

        :ets.update_element(@table, flag_key, {5, now})
      end
    rescue
      ArgumentError -> :ok
    end

    if Code.ensure_loaded?(:telemetry) do
      :telemetry.execute(
        [:greenlight, :evaluate],
        %{count: 1},
        %{flag: flag_key, result: result, reason: reason}
      )
    end

    :ok
  end

  @doc """
  Returns the unflushed local ETS delta for a single flag key.
  """
  def local_delta(flag_key) when is_binary(flag_key) do
    try do
      case :ets.lookup(@table, flag_key) do
        [{^flag_key, total, true_count, false_count, last_ts}] ->
          format_stats(total, true_count, false_count, last_ts)

        _ ->
          empty_stats()
      end
    rescue
      ArgumentError -> empty_stats()
    end
  end

  @doc """
  Returns a map of `%{flag_key => unflushed_delta}` for all keys in local ETS.
  """
  def all_local_deltas do
    try do
      :ets.tab2list(@table)
      |> Map.new(fn {flag_key, total, true_count, false_count, last_ts} ->
        {flag_key, format_stats(total, true_count, false_count, last_ts)}
      end)
    rescue
      ArgumentError -> %{}
    end
  end

  @doc """
  Merges persisted database totals from a `Greenlight.Flag` record with any
  unflushed local ETS delta for real-time accuracy.
  """
  def merge(%Flag{} = flag, local_delta) do
    db_total = flag.eval_total || 0
    db_true = flag.eval_true_count || 0
    db_false = flag.eval_false_count || 0
    db_last = flag.last_evaluated_at

    total = db_total + local_delta.total
    true_count = db_true + local_delta.true_count
    false_count = db_false + local_delta.false_count
    last_dt = latest_datetime(db_last, local_delta.last_evaluated_at)

    format_stats(total, true_count, false_count, last_dt)
  end

  @doc """
  Returns merged (Postgres + local ETS delta) stats for a single flag key.
  """
  def get(flag_key) when is_binary(flag_key) do
    delta = local_delta(flag_key)

    case Config.repo().get_by(Flag, key: flag_key) do
      %Flag{} = flag -> merge(flag, delta)
      nil -> delta
    end
  end

  @doc """
  Atomically drains all unflushed ETS deltas and persists them into Postgres.
  Registered flags get lazily inserted if not yet in `feature_flags`; unknown
  non-existent keys are skipped so typo evaluations never pollute the DB.
  """
  def flush do
    entries =
      try do
        :ets.tab2list(@table)
      rescue
        ArgumentError -> []
      end
      |> Enum.filter(fn {_key, total, _t, _f, _ts} -> total > 0 end)

    if entries == [] do
      {:ok, 0}
    else
      known_by_key = Config.known_flags_by_key()
      repo = Config.repo()

      flushed_count =
        Enum.reduce(entries, 0, fn {flag_key, d_total, d_true, d_false, last_ts}, acc ->
          # Atomically subtract the exact snapshotted deltas before DB write
          # so concurrent evaluations during flush are never lost.
          drain_ets_delta(flag_key, d_total, d_true, d_false)
          last_dt = if is_integer(last_ts) and last_ts > 0, do: DateTime.from_unix!(last_ts), else: nil

          case persist_delta(repo, flag_key, d_total, d_true, d_false, last_dt, known_by_key) do
            :ok ->
              acc + 1

            {:error, reason} ->
              # Put the drained deltas back on transient DB failure
              restore_ets_delta(flag_key, d_total, d_true, d_false)
              Logger.warning("Greenlight.Stats flush failed for #{flag_key}: #{inspect(reason)}")
              acc
          end
        end)

      {:ok, flushed_count}
    end
  end

  @doc """
  Resets both local ETS deltas and persisted Postgres stats for `flag_key` or `:all`.
  """
  def reset(:all) do
    try do
      :ets.delete_all_objects(@table)
    rescue
      ArgumentError -> :ok
    end

    from(f in Flag)
    |> Config.repo().update_all(
      set: [eval_total: 0, eval_true_count: 0, eval_false_count: 0, last_evaluated_at: nil]
    )

    :ok
  end

  def reset(flag_key) when is_binary(flag_key) do
    try do
      :ets.delete(@table, flag_key)
    rescue
      ArgumentError -> :ok
    end

    from(f in Flag, where: f.key == ^flag_key)
    |> Config.repo().update_all(
      set: [eval_total: 0, eval_true_count: 0, eval_false_count: 0, last_evaluated_at: nil]
    )

    :ok
  end

  @doc """
  Classifies a flag's lifecycle health from its config + merged eval stats.
  """
  def classify_health(flag, stats, now \\ DateTime.utc_now()) do
    globally_unconditional? =
      flag.enabled == true and (flag.overrides || []) == [] and
        (Map.get(flag, :requires) || []) == []

    old_enough? =
      case flag.updated_at do
        %DateTime{} = dt ->
          DateTime.diff(now, dt, :day) >= @stale_global_days

        _ ->
          false
      end

    cond do
      globally_unconditional? and (old_enough? or (stats.total >= 20 and stats.false_count == 0)) ->
        :ready_to_cleanup

      stats.total > 0 ->
        :active

      true ->
        :unused
    end
  end

  # ---------------------------------------------------------------------------
  # Private Helpers
  # ---------------------------------------------------------------------------

  defp persist_delta(repo, flag_key, d_total, d_true, d_false, last_dt, known_by_key) do
    try do
      {updated_count, _} = increment_db_row(repo, flag_key, d_total, d_true, d_false, last_dt)

      cond do
        updated_count > 0 ->
          :ok

        Map.has_key?(known_by_key, flag_key) ->
          # Registered flag not persisted yet — create row, then apply delta
          case Greenlight.ensure_flag(flag_key) do
            {:ok, _} ->
              increment_db_row(repo, flag_key, d_total, d_true, d_false, last_dt)
              :ok

            {:error, reason} ->
              {:error, reason}
          end

        true ->
          # Unknown/unregistered key with no DB row — evict from ETS cleanly
          try do
            :ets.delete(@table, flag_key)
          rescue
            ArgumentError -> :ok
          end

          :ok
      end
    rescue
      e -> {:error, e}
    end
  end

  defp increment_db_row(repo, flag_key, d_total, d_true, d_false, last_dt) do
    from(f in Flag,
      where: f.key == ^flag_key,
      update: [
        inc: [
          eval_total: ^d_total,
          eval_true_count: ^d_true,
          eval_false_count: ^d_false
        ],
        set: [
          last_evaluated_at:
            fragment(
              "GREATEST(COALESCE(?, ?), COALESCE(?, ?))",
              f.last_evaluated_at,
              ^last_dt,
              ^last_dt,
              f.last_evaluated_at
            )
        ]
      ]
    )
    |> repo.update_all([])
  end

  defp drain_ets_delta(flag_key, d_total, d_true, d_false) do
    try do
      :ets.update_counter(@table, flag_key, [{2, -d_total}, {3, -d_true}, {4, -d_false}])
    rescue
      ArgumentError -> :ok
    end
  end

  defp restore_ets_delta(flag_key, d_total, d_true, d_false) do
    try do
      :ets.update_counter(@table, flag_key, [{2, d_total}, {3, d_true}, {4, d_false}])
    rescue
      ArgumentError -> :ok
    end
  end

  defp latest_datetime(nil, dt), do: dt
  defp latest_datetime(dt, nil), do: dt

  defp latest_datetime(%DateTime{} = a, %DateTime{} = b) do
    if DateTime.compare(a, b) == :lt, do: b, else: a
  end

  defp format_stats(total, true_count, false_count, last_ts_or_dt) do
    safe_total = max(total, 0)
    safe_true = max(true_count, 0)
    safe_false = max(false_count, 0)

    true_pct =
      if safe_total > 0 do
        round(safe_true * 100 / safe_total)
      else
        0
      end

    last_dt =
      case last_ts_or_dt do
        %DateTime{} = dt -> dt
        ts when is_integer(ts) and ts > 0 -> DateTime.from_unix!(ts)
        _ -> nil
      end

    %{
      total: safe_total,
      true_count: safe_true,
      false_count: safe_false,
      true_pct: true_pct,
      last_evaluated_at: last_dt
    }
  end

  defp empty_stats do
    %{
      total: 0,
      true_count: 0,
      false_count: 0,
      true_pct: 0,
      last_evaluated_at: nil
    }
  end
end
