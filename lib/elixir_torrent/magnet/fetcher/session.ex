defmodule Magnet.Fetcher.Session do
  @moduledoc false

  use GenServer

  alias Magnet.Fetcher

  require Logger

  @type progress :: %{
          round: pos_integer(),
          peers_known: non_neg_integer(),
          peers_new: non_neg_integer(),
          peers_tried: non_neg_integer(),
          status: String.t()
        }

  @spec start_link({Magnet.t(), pid(), reference()}) :: GenServer.on_start()
  def start_link({%Magnet{} = magnet, caller, ref}) when is_pid(caller) and is_reference(ref) do
    GenServer.start_link(__MODULE__, {magnet, caller, ref})
  end

  @impl GenServer
  def init({%Magnet{} = magnet, caller, ref}) do
    Process.flag(:trap_exit, true)
    hash_hex = Torrent.hex_encoded_hash(magnet.hash)

    case Registry.register(Registry, {:magnet_fetch, magnet.hash}, ref) do
      {:ok, _} ->
        Process.monitor(caller)

        Logger.info(
          "[magnet_fetch] persistent_start hash=#{hash_hex} trackers=#{length(magnet.trackers)}"
        )

        stats = [
          uploaded: 0,
          downloaded: 0,
          left: Magnet.metadata_left(),
          event: Torrent.started()
        ]

        state = %{
          magnet: magnet,
          caller: caller,
          ref: ref,
          stats: stats,
          round: 0,
          known_peers: %{},
          peer_attempts: %{},
          announced_trackers: [],
          round_timer: nil,
          round_worker: nil,
          started_at_ms: System.monotonic_time(:millisecond)
        }

        send(self(), :run_round)
        {:ok, state}

      {:error, {:already_registered, _}} ->
        Logger.warning("[magnet_fetch] duplicate_session hash=#{hash_hex}")
        {:stop, {:already_fetching, hash_hex}}
    end
  end

  @impl GenServer
  def handle_info(:run_round, state) do
    if fetch_expired?(state) do
      hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)

      Logger.warning(
        "[magnet_fetch] expired hash=#{hash_hex} rounds=#{state.round} lifetime_ms=#{Fetcher.max_fetch_lifetime_ms()}"
      )

      notify_done(state, {:error, :timeout})
      {:stop, :normal, state}
    else
      do_run_round(state)
    end
  end

  def handle_info({:round_result, result}, state) do
    state = %{state | round_worker: nil}
    handle_round_result(result, state)
  end

  def handle_info(
        {:DOWN, ref, :process, worker_pid, reason},
        %{round_worker: {worker_pid, ref}} = state
      ) do
    state = %{state | round_worker: nil}

    if reason != :normal do
      hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)

      Logger.warning(
        "[magnet_fetch] round_worker_crashed hash=#{hash_hex} reason=#{inspect(reason)}"
      )

      send(self(), {:round_result, {:error, :round_worker_crashed}})
    end

    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:upgrade_magnet, %Magnet{} = incoming}, state) do
    merged = Magnet.merge_trackers(state.magnet, incoming)
    before = length(state.magnet.trackers)
    after_count = length(merged.trackers)

    if after_count > before do
      hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)

      Logger.info(
        "[magnet_fetch] upgrade_trackers hash=#{hash_hex} before=#{before} after=#{after_count}"
      )

      cancel_round_timer(state)
      updated = %{state | magnet: merged, round_timer: nil}
      send(self(), :run_round)
      {:noreply, updated}
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_info(:cancel, state) do
    cancel_round_timer(state)
    kill_round_worker(state)

    hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)
    Logger.info("[magnet_fetch] cancelled hash=#{hash_hex}")
    notify_done(state, {:error, :cancelled})
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info({:DOWN, _, :process, pid, _}, %{caller: pid} = state) do
    hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)

    Logger.info(
      "[magnet_fetch] caller_detached hash=#{hash_hex} continuing metadata fetch in background"
    )

    {:noreply, %{state | caller: nil}}
  end

  @impl GenServer
  def handle_info(_message, state), do: {:noreply, state}

  @spec handle_round_result(term(), map()) ::
          {:stop, :normal, map()} | {:noreply, map()}
  defp handle_round_result({:ok, path, trackers, private?}, state) do
    round = state.round
    hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)

    Logger.info("[magnet_fetch] metadata_ok hash=#{hash_hex} round=#{round}")

    if not private? do
      :ok = Fetcher.announce_dht_for_metadata(state.magnet.hash)
    end

    # The goodbye must not GATE the download. `stopped` only tells the tracker to
    # drop the temporary fetch-phase announce from its peer list (BEP 3); the real
    # download's `started` announce is what yields peers. Doing it inline made every
    # magnet wait for the slowest dead tracker (HTTP ~8 s, UDP black hole up to
    # 50 s, in waves of 8 trackers) ≈ 55-60 s before the first real announce.
    #
    # So dispatch it detached (supervised task, returns immediately) and then hand
    # off. Dispatching it BEFORE the hand-off keeps the useful ordering on live
    # trackers (stopped lands in ms, well before the new Announce's `started`, so
    # the goodbye cannot erase the fresh registration). `announced_trackers` is
    # cleared so `terminate/2` does not send a second goodbye for the same set.
    :ok = Fetcher.announce_stopped_async(state.magnet.hash, trackers)

    :ok =
      Fetcher.on_metadata_ok(state.magnet, path,
        peers: Map.values(state.known_peers),
        private?: private?
      )

    notify_done(state, {:ok, path})
    {:stop, :normal, %{state | announced_trackers: []}}
  end

  defp handle_round_result({:error, :info_hash_mismatch}, state) do
    notify_done(state, {:error, :info_hash_mismatch})
    {:stop, :normal, state}
  end

  defp handle_round_result({:error, _reason} = result, state) do
    round = state.round
    hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)
    backoff = Fetcher.round_backoff_ms(round, elem(result, 1))

    Logger.debug(
      "[magnet_fetch] round_retry hash=#{hash_hex} round=#{round} backoff_ms=#{backoff}"
    )

    timer = Process.send_after(self(), :run_round, backoff)

    {:noreply, %{state | round_timer: timer}}
  end

  @impl GenServer
  def terminate(_reason, state) do
    cancel_round_timer(state)
    kill_round_worker(state)
    Registry.unregister(Registry, {:magnet_fetch, state.magnet.hash})

    # Cancel/expiry/crash path: best-effort goodbye, detached so process exit (and
    # the supervisor's shutdown timeout) never waits on a dead tracker.
    :ok = Fetcher.announce_stopped_async(state.magnet.hash, state.announced_trackers)

    Magnet.Bootstrap.stop(state.magnet.hash)
    :ok
  end

  @spec cancel_round_timer(map()) :: :ok
  defp cancel_round_timer(%{round_timer: timer}) when is_reference(timer) do
    Process.cancel_timer(timer)
    :ok
  end

  defp cancel_round_timer(_state), do: :ok

  @spec kill_round_worker(map()) :: :ok
  defp kill_round_worker(%{round_worker: {pid, _ref}}) when is_pid(pid) do
    Process.exit(pid, :kill)
    :ok
  end

  defp kill_round_worker(_state), do: :ok

  defp do_run_round(state) do
    round = state.round + 1
    hash_hex = Torrent.hex_encoded_hash(state.magnet.hash)

    {known_peers, peers_new, announced_trackers} =
      Fetcher.discover_and_merge_peers(state.magnet, state.stats, state.known_peers)

    announced_trackers =
      (state.announced_trackers ++ announced_trackers) |> Enum.uniq()

    peer_attempts = Map.take(state.peer_attempts, Map.keys(known_peers))
    peers = Fetcher.select_peers_for_round(known_peers, peer_attempts, state.magnet.x_pe_peers)

    Logger.debug(
      "[magnet_fetch] round=#{round} hash=#{hash_hex} peers_known=#{map_size(known_peers)} peers_new=#{peers_new} tried=#{length(peers)}"
    )

    progress = %{
      round: round,
      peers_known: map_size(known_peers),
      peers_new: peers_new,
      peers_tried: length(peers),
      status: "fetching metadata"
    }

    notify_progress(state, progress)

    peer_attempts = Fetcher.mark_peers_attempted(peer_attempts, peers)

    parent = self()

    round_worker =
      spawn_monitor(fn ->
        result = Fetcher.fetch_metadata_round(state.magnet, peers, announced_trackers)
        send(parent, {:round_result, result})
      end)

    {:noreply,
     %{
       state
       | round: round,
         known_peers: known_peers,
         peer_attempts: peer_attempts,
         announced_trackers: announced_trackers,
         round_worker: round_worker
     }}
  end

  @spec notify_progress(map(), progress()) :: :ok
  defp notify_progress(%{caller: caller, ref: ref}, progress) when is_pid(caller) do
    if Process.alive?(caller) do
      send(caller, {:magnet_fetch_progress, ref, progress})
    end

    :ok
  end

  defp notify_progress(_state, _progress), do: :ok

  @spec notify_done(map(), {:ok, Path.t()} | {:error, term()}) :: :ok
  defp notify_done(%{caller: caller, ref: ref}, result) when is_pid(caller) do
    if Process.alive?(caller) do
      send(caller, {:magnet_fetch, ref, result})
    end

    :ok
  end

  defp notify_done(_state, _result), do: :ok

  @spec fetch_expired?(map()) :: boolean()
  defp fetch_expired?(%{started_at_ms: started_at_ms}) do
    elapsed = System.monotonic_time(:millisecond) - started_at_ms
    elapsed >= Fetcher.max_fetch_lifetime_ms()
  end
end
