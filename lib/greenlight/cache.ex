defmodule Greenlight.Cache do
  @moduledoc """
  Local ETS read-through cache for `Greenlight` flags and segments, ownership
  and periodic Postgres flushing of `Greenlight.Stats`, and optional Postgres
  `LISTEN/NOTIFY` cross-node cache invalidation (for multi-instance deploys
  like Cloud Run without Redis or distributed Erlang).
  """

  use GenServer

  require Logger

  alias Greenlight.{Config, Stats}

  @table :greenlight_flags_cache
  @max_cache_entries 2_000
  @node_id_key :greenlight_cache_node_id

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def topic, do: Config.topic()

  def node_id do
    :persistent_term.get(@node_id_key, "local")
  end

  def fetch(cache_key, loader) when is_function(loader, 0) do
    if Config.cache_enabled?() do
      now = System.monotonic_time(:millisecond)

      case lookup(cache_key, now) do
        {:hit, value} ->
          value

        :miss ->
          value = loader.()
          maybe_put(cache_key, value, now + Config.cache_ttl_ms())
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

  @doc """
  Encodes a cache invalidation key with the originating node ID for Postgres
  `NOTIFY` fanout.
  """
  def encode_notify_payload(cache_key, origin \\ node_id()) do
    encoded_key =
      case cache_key do
        :all -> "all"
        :mcp_tokens -> "mcp_tokens"
        {:segment, seg} -> "segment:#{seg}"
        key when is_binary(key) -> "flag:#{key}"
        key when is_atom(key) -> "flag:#{key}"
      end

    "#{origin}|#{encoded_key}"
  end

  @doc """
  Decodes a Postgres `NOTIFY` payload back into `{origin_id, cache_key}`.
  """
  def decode_notify_payload(payload) when is_binary(payload) do
    case String.split(payload, "|", parts: 2) do
      [origin, "all"] -> {:ok, origin, :all}
      [origin, "mcp_tokens"] -> {:ok, origin, :mcp_tokens}
      [origin, "segment:" <> seg] when seg != "" -> {:ok, origin, {:segment, seg}}
      [origin, "flag:" <> flag] when flag != "" -> {:ok, origin, flag}
      _ -> :error
    end
  end

  def decode_notify_payload(_), do: :error

  @impl true
  def init(_opts) do
    Config.validate_prerequisites!()

    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    Stats.ensure_table()

    nid = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    :persistent_term.put(@node_id_key, nid)

    if pubsub = Config.pubsub() do
      Phoenix.PubSub.subscribe(pubsub, Config.topic())
    end

    flush_ms = Config.stats_flush_interval_ms()

    if is_integer(flush_ms) and flush_ms > 0 do
      Process.flag(:trap_exit, true)
      Process.send_after(self(), :flush_stats, flush_ms)
    end

    pg_listener = maybe_start_pg_listener()

    {:ok, %{flush_ms: flush_ms, node_id: nid, pg_listener: pg_listener}}
  end

  @impl true
  def handle_info({:greenlight_updated, key}, state) do
    invalidate(key)
    {:noreply, state}
  end

  def handle_info({:notification, _pid, _ref, _channel, payload}, %{node_id: local_id} = state) do
    case decode_notify_payload(payload) do
      {:ok, origin, cache_key} when origin != local_id ->
        invalidate(cache_key)
        broadcast_local_pubsub(cache_key)

      _ ->
        :ok
    end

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

  defp maybe_start_pg_listener do
    if Config.pg_notify?() and Code.ensure_loaded?(Postgrex.Notifications) do
      try do
        repo = Config.repo()
        repo_cfg = repo.config()

        if Keyword.get(repo_cfg, :pool) == Ecto.Adapters.SQL.Sandbox do
          nil
        else
          listener_opts =
            repo_cfg
            |> Keyword.take([
              :hostname,
              :port,
              :database,
              :username,
              :password,
              :socket,
              :socket_dir,
              :ssl,
              :ssl_opts,
              :parameters,
              :types
            ])
            |> Keyword.put(:auto_reconnect, true)

          with {:ok, pid} <- apply(Postgrex.Notifications, :start_link, [listener_opts]),
               {:ok, _ref} <-
                 apply(Postgrex.Notifications, :listen, [pid, Config.pg_notify_channel()]) do
            pid
          else
            err ->
              Logger.warning("Greenlight PG LISTEN unavailable: #{inspect(err)}")
              nil
          end
        end
      rescue
        e ->
          Logger.warning("Greenlight PG LISTEN setup skipped: #{inspect(e)}")
          nil
      end
    else
      nil
    end
  end

  defp broadcast_local_pubsub(cache_key) do
    topic = Config.topic()
    msg = {:greenlight_updated, cache_key}

    cond do
      is_function(Config.broadcaster(), 2) ->
        Config.broadcaster().(topic, msg)

      pubsub = Config.pubsub() ->
        Phoenix.PubSub.broadcast(pubsub, topic, msg)

      true ->
        :ok
    end
  end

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

  defp maybe_put(cache_key, value, expires_at) do
    try do
      # Never let unbounded unknown/unregistered :not_found keys fill ETS
      allow_insert? =
        value != :not_found or
          :ets.member(@table, cache_key) or
          :ets.info(@table, :size) < @max_cache_entries

      if allow_insert? do
        :ets.insert(@table, {cache_key, value, expires_at})
      end
    rescue
      ArgumentError -> :ok
    end

    :ok
  end
end
