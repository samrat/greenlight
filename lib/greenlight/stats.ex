defmodule Greenlight.Stats do
  @moduledoc """
  Lock-free ETS evaluation telemetry and stale-flag health diagnostics.

  Tracks per-flag `total`, `true_count`, `false_count`, and `last_evaluated_at`
  using atomic `:ets.update_counter/4` (zero GenServer bottleneck and zero DB
  writes on reads) and optionally emits `[:greenlight, :evaluate]` `:telemetry`
  events whenever `:telemetry` is available.
  """

  @table :greenlight_stats
  @stale_global_days 14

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
  Records a flag evaluation in ETS and emits `[:greenlight, :evaluate]` telemetry.
  """
  def record(flag_key, result, reason) when is_binary(flag_key) and is_boolean(result) do
    now = System.system_time(:second)
    result_pos = if result, do: 3, else: 4

    try do
      :ets.update_counter(
        @table,
        flag_key,
        [{2, 1}, {result_pos, 1}],
        {flag_key, 0, 0, 0, now}
      )

      :ets.update_element(@table, flag_key, {5, now})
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
  Returns live evaluation metrics for a single flag key.
  """
  def get(flag_key) when is_binary(flag_key) do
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
  Returns a map of `%{flag_key => stats}` for all tracked flags.
  """
  def all do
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
  Resets recorded stats for a single flag key or `:all`.
  """
  def reset(:all) do
    try do
      :ets.delete_all_objects(@table)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  def reset(flag_key) when is_binary(flag_key) do
    try do
      :ets.delete(@table, flag_key)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  @doc """
  Classifies a flag's lifecycle health from its config + live eval stats:

    * `:ready_to_cleanup` — globally ON with no overrides, updated >14 days ago
      (or 100% true across >=20 evals while globally ON)
    * `:active` — evaluated at least once since boot
    * `:unused` — 0 evaluations recorded since boot
  """
  def classify_health(flag, stats, now \\ DateTime.utc_now()) do
    globally_unconditional? =
      flag.enabled == true and (flag.overrides || []) == []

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

  defp format_stats(total, true_count, false_count, last_ts) do
    true_pct =
      if total > 0 do
        round(true_count * 100 / total)
      else
        0
      end

    last_dt =
      case last_ts do
        ts when is_integer(ts) and ts > 0 -> DateTime.from_unix!(ts)
        _ -> nil
      end

    %{
      total: total,
      true_count: true_count,
      false_count: false_count,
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
