defmodule Greenlight.Cache do
  @moduledoc """
  Local ETS read-through cache for `Greenlight` flags and segments, plus
  ownership and periodic Postgres flushing of `Greenlight.Stats`.
  """

  use GenServer

  alias Greenlight.{Config, Stats}

  @table :greenlight_flags_cache

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def topic, do: Config.topic()

  def fetch(cache_key, loader) when is_function(loader, 0) do
    if Config.cache_enabled?() do
      now = System.monotonic_time(:millisecond)

      case lookup(cache_key, now) do
        {:hit, value} ->
          value

        :miss ->
          value = loader.()
          put(cache_key, value, now + Config.cache_ttl_ms())
          value
      end
    else
      loader.()
    end
  end

  def invalidate(:all) do
    try do
      :ets.delete_all_objects(@table)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  def invalidate(cache_key) do
    try do
      :ets.delete(@table, cache_key)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    Stats.ensure_table()

    if pubsub = Config.pubsub() do
      Phoenix.PubSub.subscribe(pubsub, Config.topic())
    end

    flush_ms = Config.stats_flush_interval_ms()

    if is_integer(flush_ms) and flush_ms > 0 do
      Process.flag(:trap_exit, true)
      Process.send_after(self(), :flush_stats, flush_ms)
    end

    {:ok, %{flush_ms: flush_ms}}
  end

  @impl true
  def handle_info({:greenlight_updated, key}, state) do
    invalidate(key)
    {:noreply, state}
  end

  def handle_info(:flush_stats, %{flush_ms: flush_ms} = state) do
    safe_flush()

    if is_integer(flush_ms) and flush_ms > 0 do
      Process.send_after(self(), :flush_stats, flush_ms)
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{flush_ms: flush_ms}) when is_integer(flush_ms) and flush_ms > 0 do
    safe_flush()
    :ok
  end

  def terminate(_reason, _state), do: :ok

  defp safe_flush do
    try do
      Stats.flush()
    rescue
      _ -> :ok
    end
  end

  defp lookup(cache_key, now) do
    try do
      case :ets.lookup(@table, cache_key) do
        [{^cache_key, value, expires_at}] when expires_at > now -> {:hit, value}
        _ -> :miss
      end
    rescue
      ArgumentError -> :miss
    end
  end

  defp put(cache_key, value, expires_at) do
    try do
      :ets.insert(@table, {cache_key, value, expires_at})
    rescue
      ArgumentError -> :ok
    end

    :ok
  end
end
