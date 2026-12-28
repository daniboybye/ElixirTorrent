defmodule PeerDiscovery.Announce do
  @moduledoc """
  GenServer scheduling HTTP/UDP tracker announces, scrapes, and DHT peer merges per torrent.
  """

  # :transient: the process exits normally when its torrent is gone, and must
  # not be restarted then.
  use GenServer, restart: :transient
  use Via

  import Process, only: [send_after: 3]

  alias Acceptor.Connection.Handshakes
  alias Peer.UtPex.Outbound
  alias PeerDiscovery.{Requests, StartedAnnounces}
  alias Torrent.{Model, Swarm}

  require Logger

  @enforce_keys [:torrent_pid, :hash]
  defstruct torrent_pid: nil,
            hash: nil,
            dht_hashes: [],
            # Set by `init/1`; a default here would be a compile-time dependency.
            dht_module: nil,
            tiers: [],
            tier_index: 0,
            requests: %{},
            peers: %{},
            dht_peers: [],
            dht_round_peers: [],
            # BEP 9 § Magnet URI format — x.pe endpoints handed off from Magnet.Fetcher
            # via PeerDiscovery.SeedPeers. Merged into the peer pool alongside tracker
            # and DHT peers so magnet-supplied hints keep being tried across the whole
            # torrent session, not only during metadata retrieval.
            seed_peers: [],
            private?: false,
            # Under swarm target, up to @under_target_tier_fanout tiers announce concurrently
            # (tier_index => in-flight tracker Task count). At/over target only one tier key
            # is present — BEP tier preference preserved when the swarm is healthy.
            tier_batches: %{},
            # Tier indices whose current batch yielded at least one peer. This is
            # batch-local so stale peers from a previous announce cannot keep an
            # at-target dead tier ahead of a working backup.
            tier_batch_successes: MapSet.new(),
            # Highest tier index started in the current under-target fan-out wave; used to
            # pick the next wave start after all batches complete with no peers.
            fanout_high_tier: nil,
            pex_snapshot: %{},
            last_tracker_announce_ms: nil,
            last_dht_lookup_ms: nil,
            tracker_interval_sec: nil,
            tracker_min_interval_sec: nil,
            disabled: MapSet.new(),
            # BEP 31 cooldowns are per announce URL. Values are monotonic
            # millisecond deadlines so one overloaded tracker can sit out
            # without delaying healthy siblings in the same tier.
            retry_after_ms: %{},
            # BEP 48 § Scrape convention — cached per-tracker swarm health used to skip
            # dead-swarm trackers at announce time. Keyed by announce URL.
            # %{url => %{seeders: n, leechers: n, completed: n, ts_ms: mono_ms}}
            scrape_stats: %{},
            last_scrape_ms: nil

  @pex_interval_ms 60_000
  @swarm_target_peers 80
  # Under acute peer starvation (CGNAT), black-hole tier-0 UDP (rarbg.to ~15 s) must
  # not serialize the whole announce-list — fan out a small window of tiers like
  # libtorrent under load. BEP tier order is a preference, not a hard mutex when
  # Swarm.count < target; peer connection pressure applies to dials, not trackers.
  @under_target_tier_fanout 4
  @announce_floor_sec 30
  @under_target_announce_sec 30
  # Process-dictionary key of the pending `{:parallel_announce, tier}` timers.
  @announce_timers_key {__MODULE__, :announce_timers}
  @dht_floor_sec 30
  @dht_interval_sec 300
  # BEP 5 § DHT — under acute peer pressure, re-lookup twice as often as the
  # normal under-target cadence. Threshold mirrors Peer.ConnectionManager's
  # escalation trigger, so DHT ramps up on the same torrents ConnectionManager
  # is already burning 1 s ticks on.
  @dht_critical_threshold 12
  @dht_critical_sec 15
  @peer_refresh_tick_ms 30_000
  # BEP 48 § Scrape convention — refresh cadence for tracker health checks.
  # 5 min mirrors libtorrent's ~5-min default; short enough to react to trackers
  # coming back online, long enough that scraping N trackers per torrent is cheap.
  @scrape_interval_ms 5 * 60 * 1_000
  # Initial delay before first scrape tick — let the first parallel announce
  # settle (so we don't scrape and announce a tracker back-to-back).
  @scrape_initial_delay_ms 45_000
  # Trust a scrape result as "swarm is dead" only if we heard {0,0} within this
  # window. Older data is stale — network conditions or the tracker itself may
  # have changed. Slightly longer than one scrape cycle so a single failed scrape
  # doesn't unblock announcing a known-dead tracker.
  @scrape_ttl_ms 20 * 60 * 1_000

  @spec start_link([pid() | Torrent.t()]) :: GenServer.on_start()
  def start_link([_pid, torrent] = args) do
    GenServer.start_link(__MODULE__, args, name: via(torrent.hash))
  end

  @doc false
  @spec name(Torrent.hash()) :: GenServer.name()
  def name(hash), do: via(hash)

  @spec get(Torrent.hash()) :: [Peer.t()]
  def get(hash),
    do: GenServer.call(via(hash), :get)

  @doc """
  Whether the torrent identified by `hash` is marked private per BEP 27.
  Returns `false` if the Announce process is not alive; the caller should
  check the Registry first if that distinction matters.
  """
  @spec private?(Torrent.hash()) :: boolean()
  def private?(hash) do
    GenServer.call(via(hash), :private?)
  catch
    :exit, _ -> false
  end

  @doc false
  @spec peer_list(%__MODULE__{}) :: [Peer.t()]
  def peer_list(%__MODULE__{} = state), do: merged_peers(state)

  @spec connecting_to_peers(Torrent.hash()) :: :ok
  def connecting_to_peers(hash) do
    _ignored = PeerDiscovery.ensure_announce(hash)
    GenServer.cast(via(hash), :connecting_to_peers)
  end

  @doc false
  @spec request_peer_refresh(Torrent.hash()) :: :ok
  def request_peer_refresh(hash) do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, :maybe_refresh_peers)
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec replenish_candidates(Torrent.hash()) :: :ok
  def replenish_candidates(hash) do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, :replenish_candidates)
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec tracker_announce_allowed?(%__MODULE__{}, non_neg_integer()) ::
          :ok | {:wait, non_neg_integer()}
  def tracker_announce_allowed?(%__MODULE__{} = state, now_ms) do
    # Under target with no tracker peers yet, do not apply the 30 s floor across
    # tiers — an empty announce on tier N (rarbg.to → peers=[]) must not block
    # tier N+1 (opentrackr). BEP min-interval still applies once a tracker yields
    # peers (see apply_tracker_response/5).
    if starved_with_no_tracker_peers?(state) do
      :ok
    else
      min_sec = global_min_interval_sec(state)
      interval_sec = tracker_announce_interval_sec(state)
      required_ms = max(min_sec, interval_sec) * 1_000

      case state.last_tracker_announce_ms do
        nil ->
          :ok

        last when now_ms - last >= required_ms ->
          :ok

        last ->
          {:wait, required_ms - (now_ms - last)}
      end
    end
  end

  @doc false
  @spec dht_lookup_allowed?(%__MODULE__{}, non_neg_integer()) :: :ok | {:wait, non_neg_integer()}
  def dht_lookup_allowed?(%__MODULE__{} = state, now_ms) do
    interval_sec = dht_lookup_interval_sec(state)
    required_ms = interval_sec * 1_000

    case state.last_dht_lookup_ms do
      nil ->
        :ok

      last when now_ms - last >= required_ms ->
        :ok

      last ->
        {:wait, required_ms - (now_ms - last)}
    end
  end

  @doc false
  @spec dead_tier_advance_interval(%__MODULE__{}, non_neg_integer()) :: non_neg_integer()
  def dead_tier_advance_interval(%__MODULE__{} = state, tier_index),
    do: dead_tier_advance_sec(state, tier_index)

  @doc false
  @spec parallel_tier_reschedule_interval(%__MODULE__{}, non_neg_integer()) ::
          non_neg_integer()
  def parallel_tier_reschedule_interval(%__MODULE__{} = state, fallback_sec),
    do: parallel_tier_reschedule_sec(state, fallback_sec)

  @doc false
  @spec parallel_tier_failure_advance_interval(
          %__MODULE__{},
          non_neg_integer(),
          non_neg_integer()
        ) ::
          non_neg_integer()
  def parallel_tier_failure_advance_interval(%__MODULE__{} = state, tier_index, fallback_sec),
    do: parallel_tier_failure_advance_sec(state, tier_index, fallback_sec)

  @doc false
  @spec tracker_request_opts(%__MODULE__{}) :: Tracker.request_opts()
  def tracker_request_opts(%__MODULE__{} = state), do: tracker_request_opts_for(state)

  @doc false
  @spec resolve_announcable_tier_index(%__MODULE__{}, non_neg_integer()) ::
          {non_neg_integer(), :live | :ring_exhausted}
  def resolve_announcable_tier_index(%__MODULE__{} = state, start_index) do
    {_state, tier_index, status} = resolve_announcable_tier(state, start_index)
    {tier_index, status}
  end

  @doc false
  @spec under_target_tier_fanout() :: pos_integer()
  def under_target_tier_fanout, do: @under_target_tier_fanout

  @doc false
  @spec tier_batches_active?(%__MODULE__{}) :: boolean()
  def tier_batches_active?(%__MODULE__{tier_batches: batches}), do: map_size(batches) > 0

  @doc false
  @spec tracker_peers_empty?(%__MODULE__{}) :: boolean()
  def tracker_peers_empty?(%__MODULE__{peers: peers}) do
    peers
    |> Map.values()
    |> List.flatten() == []
  end

  @doc false
  @spec dispatch_task_message(%__MODULE__{}, term()) :: %__MODULE__{}
  def dispatch_task_message(%__MODULE__{} = state, message) do
    case handle_info(message, state) do
      {:noreply, new_state} -> new_state
      {:stop, _, new_state} -> new_state
    end
  end

  @doc false
  @spec apply_pex_snapshot(%__MODULE__{}, %{Peer.UtPex.endpoint() => Peer.UtPex.Entry.t()}) ::
          %__MODULE__{}
  def apply_pex_snapshot(%__MODULE__{} = state, current) when is_map(current) do
    apply_pex_snapshot_delta(state, current)
  end

  @doc false
  @spec pop_request(%__MODULE__{}, reference()) :: {term(), %__MODULE__{}}
  def pop_request(%__MODULE__{requests: requests} = state, ref) do
    {meta, requests} = Map.pop(requests, ref)
    {meta, %{state | requests: requests}}
  end

  # Stopping waits this long for the trackers. The event is a courtesy, and a host
  # application that is quitting usually has about 10 seconds before it is killed.
  # Hackney can need 5 more of them to give up a connection that is still open.
  @stopped_announce_timeout 3_000
  # Shorter than the limit above, so that the HTTP client gives up on its own.
  @stopped_http_timeout 2_500

  @spec stopped_announce(Torrent.hash()) :: :ok
  def stopped_announce(hash) do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.call(pid, :stopped_announce, @stopped_announce_timeout + 1_000)
    end
  catch
    :exit, _ -> :ok
  end

  @spec init([pid() | Torrent.t() | keyword()]) :: {:ok, %__MODULE__{}}
  def init([pid, torrent]), do: init([pid, torrent, []])

  def init([pid, torrent, opts]) do
    Process.monitor(pid)

    state = init_state(pid, torrent, opts)
    maybe_offer_seed_peers(state)
    schedule_init_discovery(state, state.tiers)
    {:ok, state}
  end

  @spec init_state(pid(), Torrent.t(), keyword()) :: %__MODULE__{}
  defp init_state(pid, torrent, opts) do
    # BEP 12 chooses the initial tracker order once per torrent session. Keep
    # that order in state thereafter; successful trackers may still move to
    # the front, but ordinary re-announces must not reshuffle the tier.
    tiers =
      torrent.metadata
      |> extract_tiers()
      |> Enum.map(&Enum.shuffle/1)

    bootstrap_torrent_nodes(torrent.metadata)
    seed_peers = PeerDiscovery.SeedPeers.take(torrent.hash)

    %__MODULE__{
      torrent_pid: pid,
      hash: torrent.hash,
      dht_hashes: Torrent.discovery_swarm_hashes(torrent),
      dht_module: Keyword.get(opts, :dht_module, DHT),
      tiers: tiers,
      private?: Torrent.private?(torrent),
      pex_snapshot: %{},
      seed_peers: seed_peers
    }
  end

  @spec maybe_offer_seed_peers(%__MODULE__{}) :: :ok
  defp maybe_offer_seed_peers(%__MODULE__{hash: hash, seed_peers: seed_peers}) do
    if seed_peers != [] do
      Logger.info(
        "[peer_discovery] seed_peers_loaded hash=#{Torrent.hex_encoded_hash(hash)} count=#{length(seed_peers)}"
      )

      send(self(), :offer_seed_peers)
    end

    :ok
  end

  @spec schedule_init_discovery(%__MODULE__{}, [[String.t()]]) :: :ok
  defp schedule_init_discovery(%__MODULE__{} = state, tiers) do
    schedule_first_announces(state, tiers)
    if pex_allowed?(state), do: schedule_pex(self(), @pex_interval_ms)
    send_after(self(), :peer_refresh_tick, @peer_refresh_tick_ms)

    if tiers != [] do
      send_after(self(), :scrape_tick, @scrape_initial_delay_ms)
    end

    :ok
  end

  @spec schedule_first_announces(%__MODULE__{}, [[String.t()]]) :: :ok
  defp schedule_first_announces(%__MODULE__{} = state, tiers) do
    cond do
      tiers != [] ->
        {state, first_tier, first_status} = resolve_announcable_tier(state, 0)

        Logger.info(
          "[peer_discovery] first_announce_scheduled hash=#{Torrent.hex_encoded_hash(state.hash)} tier=#{first_tier} trackers=#{length(Enum.at(tiers, first_tier) || [])}"
        )

        case first_status do
          :live -> send(self(), {:parallel_announce, first_tier})
          :ring_exhausted -> schedule_exhausted_retry(state, first_tier)
        end

        if dht_allowed?(state), do: send(self(), :dht_lookup)

      dht_allowed?(state) ->
        Logger.info(
          "[peer_discovery] first_announce_scheduled hash=#{Torrent.hex_encoded_hash(state.hash)} tier=none dht_only=true"
        )

        send(self(), :dht_lookup)

      true ->
        :ok
    end

    :ok
  end

  @spec spawn_dht_hash_lookups(%__MODULE__{}, module(), non_neg_integer()) :: %__MODULE__{}
  defp spawn_dht_hash_lookups(state, dht_module, now_ms) do
    state =
      Enum.reduce(dht_hashes(state), %{state | dht_round_peers: []}, fn dht_hash, acc ->
        %Task{ref: ref} =
          Task.Supervisor.async_nolink(Requests, dht_module, :get_peers, [dht_hash])

        put_in(acc, [Access.key!(:requests), ref], {:dht, dht_hash})
      end)

    %{state | last_dht_lookup_ms: now_ms}
  end

  @spec handle_call(term(), GenServer.from(), %__MODULE__{}) ::
          {:reply, [Peer.t()] | boolean() | :ok, %__MODULE__{}}
  def handle_call(:get, _, state),
    do: {:reply, merged_peers(state), state}

  def handle_call(:private?, _, %__MODULE__{private?: private?} = state),
    do: {:reply, private?, state}

  def handle_call(:stopped_announce, _, %__MODULE__{hash: hash, tiers: tiers} = state) do
    urls =
      tiers
      |> List.flatten()
      |> Enum.uniq()

    opts = [http_timeout_ms: @stopped_http_timeout]

    # Side by side, so that one dead tracker does not keep the event from the others.
    Requests
    |> Task.Supervisor.async_stream_nolink(urls, Tracker, :request!, [hash, :auto, opts],
      max_concurrency: max(length(urls), 1),
      ordered: false,
      timeout: @stopped_announce_timeout,
      on_timeout: :kill_task
    )
    |> Stream.run()

    {:reply, :ok, state}
  end

  @spec handle_cast(term(), %__MODULE__{}) :: {:noreply, %__MODULE__{}}
  def handle_cast(:connecting_to_peers, state) do
    peer_list = merged_peers(state)

    tracker_count =
      state.peers
      |> Map.values()
      |> List.flatten()
      |> length()

    dht_count = length(state.dht_peers)

    Logger.debug(
      "[peer_dial] hash=#{Torrent.hex_encoded_hash(state.hash)} discovered=#{length(peer_list)} tracker=#{tracker_count} dht=#{dht_count} connected=#{Swarm.count(state.hash)}"
    )

    :ok = Peer.ConnectionManager.offer_peers(state.hash, peer_list)
    Peer.ConnectionManager.kick(state.hash)
    {:noreply, state}
  end

  def handle_cast(:maybe_refresh_peers, state) do
    {:noreply, maybe_refresh_under_target(state)}
  end

  def handle_cast(:replenish_candidates, state) do
    peers = merged_peers(state)

    if peers != [] do
      :ok = Peer.ConnectionManager.offer_peers(state.hash, peers)
      Peer.ConnectionManager.kick(state.hash)
    end

    {:noreply, state}
  end

  @spec handle_info(term(), %__MODULE__{}) ::
          {:noreply, %__MODULE__{}} | {:stop, :normal, %__MODULE__{}}
  def handle_info(:peer_refresh_tick, state) do
    send_after(self(), :peer_refresh_tick, @peer_refresh_tick_ms)
    {:noreply, maybe_refresh_under_target(state)}
  end

  def handle_info(:offer_seed_peers, %__MODULE__{hash: hash} = state) do
    peers = merged_peers(state)

    if peers != [] do
      :ok = Peer.ConnectionManager.offer_peers(hash, peers)
      Peer.ConnectionManager.kick(hash)
    end

    {:noreply, state}
  end

  def handle_info({:parallel_announce, start_tier}, %__MODULE__{} = state) do
    now = System.monotonic_time(:millisecond)

    case tracker_announce_allowed?(state, now) do
      {:wait, delay_ms} ->
        arm_parallel_announce(start_tier, delay_ms)
        {:noreply, state}

      :ok ->
        if Swarm.count(state.hash) >= @swarm_target_peers do
          {:noreply, handle_at_target_tier_announce(state, start_tier)}
        else
          handle_under_target_tier_fanout(state, start_tier)
        end
    end
  end

  def handle_info(:pex_broadcast, state) do
    state = maybe_broadcast_pex(state)
    if pex_allowed?(state), do: schedule_pex(self(), @pex_interval_ms)
    {:noreply, state}
  end

  def handle_info({ref, {event, %Tracker.Response{} = response}}, state) when event in 0..3 do
    case Map.pop(state.requests, ref) do
      {nil, _} ->
        {:noreply, state}

      {{announce, tier_index, _tracker_index}, requests} ->
        state = apply_tracker_response(state, announce, tier_index, event, response)

        state = dec_tier_batch(state, tier_index)
        {:noreply, %{state | requests: requests}}
    end
  end

  def handle_info({ref, {event, result}}, state) when event in 0..3 or is_nil(event),
    do: handle_info({ref, result}, state)

  def handle_info(:dht_lookup, %__MODULE__{} = state) do
    cond do
      not dht_allowed?(state) ->
        {:noreply, state}

      dht_request_pending?(state) ->
        {:noreply, state}

      true ->
        now = System.monotonic_time(:millisecond)

        case dht_lookup_allowed?(state, now) do
          {:wait, delay_ms} ->
            send_after(self(), :dht_lookup, delay_ms)
            {:noreply, state}

          :ok ->
            dht_module = state.dht_module
            now_ms = now
            state = spawn_dht_hash_lookups(state, dht_module, now_ms)
            {:noreply, state}
        end
    end
  end

  def handle_info({ref, {:ok, peer_list}}, state) when is_list(peer_list) do
    {request, state} = pop_request(state, ref)

    case request do
      {:dht, _dht_hash} ->
        state = merge_dht_round_peers(state, peer_list)
        maybe_handshake_dht_peers(state, peer_list)
        {:noreply, maybe_finish_dht_round(state)}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:scrape_tick, %__MODULE__{} = state) do
    send_after(self(), :scrape_tick, @scrape_interval_ms)
    {:noreply, start_scrapes(state)}
  end

  # BEP 48 scrape success — cache {seeders, leechers, completed} against the
  # announce URL. Used later in start_parallel_tier/3 to skip trackers whose
  # swarm is empty (0/0) so we don't burn a full-tier parallel announce on
  # a dead swarm every 30 s while under target.
  def handle_info({ref, %{seeders: _, leechers: _, completed: _} = stats}, state) do
    case pop_request(state, ref) do
      {{:scrape, announce}, state} ->
        now = System.monotonic_time(:millisecond)

        Logger.debug(
          "[tracker_scrape] ok hash=#{Torrent.hex_encoded_hash(state.hash)} tracker=#{announce} seeders=#{stats.seeders} leechers=#{stats.leechers} completed=#{stats.completed}"
        )

        entry = Map.put(stats, :ts_ms, now)
        {:noreply, put_in(state.scrape_stats[announce], entry)}

      {_, _} ->
        {:noreply, state}
    end
  end

  def handle_info({ref, {:error, _reason}}, state) do
    {request, state} = pop_request(state, ref)

    case request do
      {:dht, _dht_hash} ->
        {:noreply, maybe_finish_dht_round(state)}

      nil ->
        {:noreply, state}

      {_announce, tier_index, _tracker_index} ->
        {:noreply, dec_tier_batch(state, tier_index)}
    end
  end

  def handle_info({:DOWN, _, :process, pid, _}, %__MODULE__{torrent_pid: p} = state)
      when pid === p,
      do: {:stop, :normal, state}

  def handle_info({:DOWN, _, :process, _, :normal}, state),
    do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _, _}, state) do
    {request, state} = pop_request(state, ref)

    case request do
      {:dht, _dht_hash} ->
        {:noreply, maybe_finish_dht_round(state)}

      {_announce, tier_index, _tracker_index} ->
        {:noreply, dec_tier_batch(state, tier_index)}

      _ ->
        {:noreply, state}
    end
  end

  # `retry_in: "never"` means the tracker is permanently unusable — a dead DNS
  # name (nxdomain, e.g. the defunct rarbg trackers) or a host that isn't a
  # tracker at all. Previously "never" was mapped to a 0s retry, so the dead
  # host was re-announced every cycle forever (pointless DNS lookups + log
  # noise). Now we disable it: drop it from the announce rotation for this
  # session, like libtorrent marks a tracker "not working".
  def handle_info({ref, %Tracker.Error{retry_in: retry_in} = error}, state)
      when retry_in in ["never", :never] do
    {meta, state} = pop_request(state, ref)

    case meta do
      {announce, tier_index, _tracker_index} ->
        Logger.debug(
          "[tracker_announce] disabled announce=#{announce} reason=#{inspect(error.reason)}"
        )

        state =
          state
          |> Map.update!(:disabled, &MapSet.put(&1, announce))
          |> Map.update!(:peers, &Map.delete(&1, announce))
          |> dec_tier_batch(tier_index)

        {:noreply, state}

      {:scrape, announce} ->
        # BEP 48 not supported (:not_scrapeable or DNS "never"): remember so
        # the next scrape tick doesn't re-fire against this URL, but leave the
        # announce pipeline untouched — many trackers scrape=404 but announce=OK.
        Logger.debug(
          "[tracker_scrape] unsupported hash=#{Torrent.hex_encoded_hash(state.hash)} tracker=#{announce} reason=#{inspect(error.reason)}"
        )

        {:noreply, put_in(state.scrape_stats[announce], %{unsupported: true})}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({ref, %Tracker.Error{retry_in: retry_in} = error}, state)
      when not is_nil(retry_in) do
    timeout = retry_interval_seconds(retry_in)
    {:noreply, parallel_tracker_error(state, ref, timeout, error.reason)}
  end

  def handle_info({ref, %Tracker.Error{reason: reason}}, state) do
    timeout = retry_interval_seconds(nil)
    {:noreply, parallel_tracker_error(state, ref, timeout, reason)}
  end

  # Every shape a tracker task is supposed to return is matched above, so this
  # clause means we got something nobody wrote. Carry the term — naming only the
  # category would leave the same "reason with no evidence" this module just
  # stopped emitting.
  def handle_info({ref, other}, state) do
    timeout = Tracker.default_failure_interval()
    {:noreply, parallel_tracker_error(state, ref, timeout, {:unexpected_reply, other})}
  end

  @spec start_parallel_tier(%__MODULE__{}, non_neg_integer(), [String.t()]) :: %__MODULE__{}
  defp start_parallel_tier(%__MODULE__{} = state, tier_index, tier) do
    now = System.monotonic_time(:millisecond)
    active = parallel_tier_active_trackers(state, tier, now)
    {alive, dead} = parallel_tier_alive_dead(state, active, now)
    log_parallel_tier_dead_skip(state.hash, tier_index, dead, alive)

    if alive == [] do
      parallel_tier_no_alive(state, tier_index)
    else
      launch_parallel_tier(state, tier_index, alive)
    end
  end

  # Skip trackers disabled earlier this session (dead DNS / not-a-tracker)
  # and trackers whose own BEP 31 cooldown has not elapsed. Cooldown is
  # deliberately URL-local: ready siblings remain in this parallel batch.
  @spec parallel_tier_active_trackers(%__MODULE__{}, [String.t()], non_neg_integer()) ::
          [{String.t(), non_neg_integer()}]
  defp parallel_tier_active_trackers(%__MODULE__{} = state, tier, now_ms) do
    tier
    |> Enum.with_index()
    |> Enum.filter(fn {announce, _tracker_index} ->
      not MapSet.member?(state.disabled, announce) and
        tracker_retry_ready?(state, announce, now_ms)
    end)
  end

  # BEP 48 — also skip trackers with a fresh {0,0} scrape (dead swarm for
  # this info_hash). Kept separate from `disabled` so a later scrape or a
  # TTL expiry can re-include them without a restart.
  @spec parallel_tier_alive_dead(
          %__MODULE__{},
          [{String.t(), non_neg_integer()}],
          non_neg_integer()
        ) :: {[{String.t(), non_neg_integer()}], [{String.t(), non_neg_integer()}]}
  defp parallel_tier_alive_dead(%__MODULE__{} = state, active, now_ms) do
    Enum.split_with(active, fn {announce, _tracker_index} ->
      tracker_alive?(state, announce, now_ms)
    end)
  end

  @spec log_parallel_tier_dead_skip(
          Torrent.hash(),
          non_neg_integer(),
          [{String.t(), non_neg_integer()}],
          [{String.t(), non_neg_integer()}]
        ) :: :ok
  defp log_parallel_tier_dead_skip(hash, tier_index, dead, alive) do
    if dead != [] do
      Logger.debug(
        "[tracker_scrape] tier_skip hash=#{Torrent.hex_encoded_hash(hash)} tier=#{tier_index} dead=#{length(dead)} alive=#{length(alive)}"
      )
    end

    :ok
  end

  @spec parallel_tier_no_alive(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp parallel_tier_no_alive(%__MODULE__{hash: hash, tiers: tiers} = state, tier_index) do
    # Under target, fan-out collection skips empty tiers; at target, hop serially.
    if Swarm.count(hash) >= @swarm_target_peers do
      next = next_tier_index(tiers, tier_index)
      schedule_parallel_announce(state, next, dead_tier_advance_sec(state, tier_index))
    end

    state
  end

  @spec launch_parallel_tier(
          %__MODULE__{},
          non_neg_integer(),
          [{String.t(), non_neg_integer()}]
        ) :: %__MODULE__{}
  defp launch_parallel_tier(%__MODULE__{hash: hash} = state, tier_index, alive) do
    Logger.debug(
      "[tracker_announce] parallel hash=#{Torrent.hex_encoded_hash(hash)} tier=#{tier_index} trackers=#{length(alive)}"
    )

    requests = spawn_parallel_tracker_tasks(state, tier_index, alive)
    tier_batches = Map.put(state.tier_batches, tier_index, length(alive))
    tier_batch_successes = MapSet.delete(state.tier_batch_successes, tier_index)

    %{
      state
      | tier_index: tier_index,
        requests: requests,
        tier_batches: tier_batches,
        tier_batch_successes: tier_batch_successes
    }
  end

  @spec spawn_parallel_tracker_tasks(
          %__MODULE__{},
          non_neg_integer(),
          [{String.t(), non_neg_integer()}]
        ) :: map()
  defp spawn_parallel_tracker_tasks(%__MODULE__{hash: hash} = state, tier_index, alive) do
    tracker_opts = tracker_request_opts_for(state)

    Enum.reduce(alive, state.requests, fn {announce, tracker_index}, acc ->
      %Task{ref: ref} =
        Task.Supervisor.async_nolink(Requests, Tracker, :request_with_event!, [
          announce,
          hash,
          tracker_opts
        ])

      Map.put(acc, ref, {announce, tier_index, tracker_index})
    end)
  end

  # At/over swarm target: one tier at a time (BEP tier semantics).
  @spec handle_at_target_tier_announce(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp handle_at_target_tier_announce(%__MODULE__{} = state, start_tier) do
    if tier_batches_active?(state) do
      state
    else
      {state, tier_index, resolve_status} = resolve_announcable_tier(state, start_tier)

      if resolve_status == :ring_exhausted do
        schedule_exhausted_retry(state, tier_index)
      else
        start_announcable_tier(state, tier_index)
      end
    end
  end

  @spec start_announcable_tier(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp start_announcable_tier(%__MODULE__{tiers: tiers} = state, tier_index) do
    case Enum.fetch(tiers, tier_index) do
      {:ok, tier} when tier != [] ->
        start_parallel_tier(state, tier_index, tier)

      {:ok, []} ->
        next = next_tier_index(tiers, tier_index)
        schedule_parallel_announce(state, next, dead_tier_advance_sec(state, tier_index))
        state

      :error ->
        send(self(), {:parallel_announce, 0})
        state
    end
  end

  # Under swarm target: fan out up to @under_target_tier_fanout announcable tiers
  # concurrently (global, not per-wave). Black-hole tier-0 UDP must not block
  # tier 1+ (opentrackr), but escalate refresh must not stack unbounded waves.
  @spec handle_under_target_tier_fanout(%__MODULE__{}, non_neg_integer()) ::
          {:noreply, %__MODULE__{}}
  defp handle_under_target_tier_fanout(%__MODULE__{} = state, start_tier) do
    slots = @under_target_tier_fanout - map_size(state.tier_batches)

    if slots <= 0 do
      {:noreply, state}
    else
      {state, tiers_to_start} = collect_fanout_tiers(state, start_tier, slots)

      case tiers_to_start do
        [] ->
          {:noreply, maybe_schedule_exhausted_fanout(state, start_tier)}

        started ->
          high_tier =
            started
            |> Enum.map(&elem(&1, 0))
            |> Enum.max()

          state = apply_fanout_tier_starts(state, started, high_tier)
          {:noreply, state}
      end
    end
  end

  @spec maybe_schedule_exhausted_fanout(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp maybe_schedule_exhausted_fanout(state, start_tier) do
    {_state, tier_index, status} = resolve_announcable_tier(state, start_tier)

    if status == :ring_exhausted do
      schedule_exhausted_retry(state, tier_index)
    end

    state
  end

  @spec schedule_exhausted_retry(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp schedule_exhausted_retry(state, tier_index) do
    interval = parallel_tier_reschedule_sec(state, Tracker.default_interval())
    schedule_parallel_announce(state, tier_index, interval)
    state
  end

  @spec apply_fanout_tier_starts(
          %__MODULE__{},
          [{non_neg_integer(), [String.t()]}],
          non_neg_integer()
        ) ::
          %__MODULE__{}
  defp apply_fanout_tier_starts(state, started, high_tier) do
    Enum.reduce(started, %{state | fanout_high_tier: high_tier}, fn {tier_index, tier}, acc ->
      start_parallel_tier(acc, tier_index, tier)
    end)
  end

  @spec collect_fanout_tiers(%__MODULE__{}, non_neg_integer(), pos_integer()) ::
          {%__MODULE__{}, [{non_neg_integer(), [String.t()]}]}
  defp collect_fanout_tiers(%__MODULE__{} = state, start_index, max_count) do
    now = System.monotonic_time(:millisecond)
    tier_count = length(state.tiers)
    selected = MapSet.new(Map.keys(state.tier_batches))

    do_collect_fanout_tiers(
      state,
      start_index,
      max_count,
      0,
      now,
      tier_count,
      selected,
      []
    )
  end

  @spec do_collect_fanout_tiers(
          %__MODULE__{},
          non_neg_integer(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          MapSet.t(),
          [{non_neg_integer(), [String.t()]}]
        ) :: {%__MODULE__{}, [{non_neg_integer(), [String.t()]}]}
  defp do_collect_fanout_tiers(
         state,
         _tier_index,
         max_count,
         _hops,
         _now_ms,
         _tier_count,
         _selected,
         acc
       )
       when length(acc) >= max_count do
    {state, Enum.reverse(acc)}
  end

  defp do_collect_fanout_tiers(
         state,
         _tier_index,
         _max_count,
         hops,
         _now_ms,
         tier_count,
         _selected,
         acc
       )
       when hops >= tier_count do
    {state, Enum.reverse(acc)}
  end

  defp do_collect_fanout_tiers(
         %__MODULE__{tier_batches: batches, tiers: tiers} = state,
         tier_index,
         max_count,
         hops,
         now_ms,
         tier_count,
         selected,
         acc
       ) do
    if Map.has_key?(batches, tier_index) or MapSet.member?(selected, tier_index) do
      next = next_tier_index(tiers, tier_index)

      do_collect_fanout_tiers(state, next, max_count, hops + 1, now_ms, tier_count, selected, acc)
    else
      ctx = %{
        max_count: max_count,
        hops: hops,
        now_ms: now_ms,
        tier_count: tier_count,
        selected: selected,
        acc: acc
      }

      resolve_fanout_tier(state, tiers, tier_index, ctx)
    end
  end

  @spec resolve_fanout_tier(%__MODULE__{}, [[String.t()]], non_neg_integer(), map()) ::
          {%__MODULE__{}, [{non_neg_integer(), [String.t()]}]}
  defp resolve_fanout_tier(state, tiers, tier_index, ctx) do
    {state, resolved_index, status} = resolve_announcable_tier(state, tier_index)

    cond do
      status == :ring_exhausted and ctx.acc == [] ->
        {state, []}

      status == :ring_exhausted ->
        {state, Enum.reverse(ctx.acc)}

      Map.has_key?(state.tier_batches, resolved_index) or
          MapSet.member?(ctx.selected, resolved_index) ->
        next = next_tier_index(tiers, resolved_index)

        do_collect_fanout_tiers(
          state,
          next,
          ctx.max_count,
          ctx.hops + 1,
          ctx.now_ms,
          ctx.tier_count,
          ctx.selected,
          ctx.acc
        )

      true ->
        fanout_fetch_tier(state, tiers, resolved_index, ctx)
    end
  end

  @spec fanout_fetch_tier(%__MODULE__{}, [[String.t()]], non_neg_integer(), map()) ::
          {%__MODULE__{}, [{non_neg_integer(), [String.t()]}]}
  defp fanout_fetch_tier(state, tiers, resolved_index, ctx) do
    case Enum.fetch(tiers, resolved_index) do
      {:ok, tier} -> fanout_add_tier(state, tiers, resolved_index, tier, ctx)
      :error -> {state, Enum.reverse(ctx.acc)}
    end
  end

  @spec fanout_add_tier(
          %__MODULE__{},
          [[String.t()]],
          non_neg_integer(),
          [String.t()],
          map()
        ) :: {%__MODULE__{}, [{non_neg_integer(), [String.t()]}]}
  defp fanout_add_tier(state, tiers, resolved_index, tier, ctx) do
    alive = announcable_trackers_in_tier(state, tier, ctx.now_ms)
    next = next_tier_index(tiers, resolved_index)

    if alive != [] do
      selected = MapSet.put(ctx.selected, resolved_index)

      do_collect_fanout_tiers(
        state,
        next,
        ctx.max_count,
        ctx.hops + 1,
        ctx.now_ms,
        ctx.tier_count,
        selected,
        [{resolved_index, tier} | ctx.acc]
      )
    else
      do_collect_fanout_tiers(
        state,
        next,
        ctx.max_count,
        ctx.hops + 1,
        ctx.now_ms,
        ctx.tier_count,
        ctx.selected,
        ctx.acc
      )
    end
  end

  @spec apply_tracker_response(
          %__MODULE__{},
          String.t(),
          non_neg_integer(),
          0..3,
          Tracker.Response.t()
        ) :: %__MODULE__{}
  defp apply_tracker_response(state, announce, tier_index, event, response) do
    # The global announce floor starts only after a tracker yielded usable peers.
    # A zero-peer answer participates in whole-tier failover, and the failed URL
    # is not revisited until the tier ring wraps and applies its backoff.
    now = System.monotonic_time(:millisecond)

    state =
      state
      |> promote_tracker(tier_index, announce)
      |> put_in([Access.key!(:peers), announce], response.peers)
      |> Map.put(:tracker_interval_sec, response.interval)
      |> Map.put(:tracker_min_interval_sec, response.min_interval)
      |> hold_tracker_for_min_interval(announce, response.min_interval)
      |> mark_tier_batch_success(tier_index, response.peers)
      |> maybe_stamp_last_tracker_announce(response, now)

    log_tracker_success(state.hash, announce, response)

    # BEP 3 § Tracker HTTP protocol — a tracker answered, so if this announce
    # carried `started` our session is now open from its point of view. Remember
    # that for this BEAM lifetime only (see `PeerDiscovery.StartedAnnounces`): an
    # in-process resume must then announce event-less, while a restore after a
    # real app restart reads an empty table and re-sends `started`. Recorded on
    # the success path rather than at request-build time, so a `started` that
    # reached nobody (dead URL, timeout) still counts as owed.
    if event === Torrent.started(), do: StartedAnnounces.put(state.hash)

    Model.update_event(state.hash, event)

    if dht_allowed?(state) do
      announce_dht_hashes(state)
    end

    if Model.get(state.hash, :peer_status) != :seed do
      Acceptor.handshakes(response.peers, state.hash)
    end

    state
  end

  @spec dec_tier_batch(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp dec_tier_batch(%__MODULE__{tier_batches: batches} = state, tier_index) do
    case Map.get(batches, tier_index) do
      nil ->
        state

      1 ->
        batch_succeeded? = MapSet.member?(state.tier_batch_successes, tier_index)

        state
        |> clear_tier_batch(tier_index)
        |> schedule_after_tier_batch_complete(tier_index, batch_succeeded?)

      remaining when remaining > 1 ->
        %{state | tier_batches: Map.put(batches, tier_index, remaining - 1)}
    end
  end

  @spec clear_tier_batch(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp clear_tier_batch(%__MODULE__{tier_batches: batches} = state, tier_index) do
    %{
      state
      | tier_batches: Map.delete(batches, tier_index),
        tier_batch_successes: MapSet.delete(state.tier_batch_successes, tier_index)
    }
  end

  @spec schedule_after_tier_batch_complete(%__MODULE__{}, non_neg_integer(), boolean()) ::
          %__MODULE__{}
  defp schedule_after_tier_batch_complete(%__MODULE__{} = state, tier_index, batch_succeeded?) do
    if Swarm.count(state.hash) >= @swarm_target_peers do
      schedule_at_target_tier_batch_complete(state, tier_index, batch_succeeded?)
    else
      schedule_under_target_tier_batch_complete(state, tier_index)
    end
  end

  @spec schedule_at_target_tier_batch_complete(%__MODULE__{}, non_neg_integer(), boolean()) ::
          %__MODULE__{}
  defp schedule_at_target_tier_batch_complete(state, tier_index, true) do
    interval = batch_announce_interval(state)
    schedule_parallel_announce(state, tier_index, interval)
    state
  end

  defp schedule_at_target_tier_batch_complete(state, tier_index, false) do
    next = next_tier_index(state.tiers, tier_index)

    interval =
      parallel_tier_failure_advance_sec(state, tier_index, Tracker.default_failure_interval())

    schedule_parallel_announce(state, next, interval)
    state
  end

  @spec schedule_under_target_tier_batch_complete(%__MODULE__{}, non_neg_integer()) ::
          %__MODULE__{}
  defp schedule_under_target_tier_batch_complete(%__MODULE__{} = state, tier_index) do
    if reschedule_same_tier_after_batch?(state) do
      interval = batch_announce_interval(state)
      schedule_parallel_announce(state, tier_index, interval)
      state
    else
      maybe_continue_fanout_wave(state, tier_index)
    end
  end

  @spec parallel_tracker_error(%__MODULE__{}, reference(), non_neg_integer(), term()) ::
          %__MODULE__{}
  defp parallel_tracker_error(%__MODULE__{} = state, ref, timeout_seconds, reason) do
    {meta, requests} = Map.pop(state.requests, ref)

    case meta do
      nil ->
        state

      {:scrape, announce} ->
        # Scrape failures are non-fatal — the tracker's announce endpoint may
        # still work. Drop the request, leave parallel state and `disabled`
        # untouched. Retry on next @scrape_interval_ms tick.
        log_scrape_failure(state.hash, announce, reason)
        %{state | requests: requests}

      {announce, tier_index, _tracker_index} ->
        log_tracker_failure(state.hash, announce, reason)
        drop_failed_announce(state, requests, announce, tier_index, timeout_seconds)
    end
  end

  @spec drop_failed_announce(
          %__MODULE__{},
          map(),
          String.t(),
          non_neg_integer(),
          non_neg_integer()
        ) :: %__MODULE__{}
  defp drop_failed_announce(state, requests, announce, tier_index, timeout_seconds) do
    state
    |> Map.put(:requests, requests)
    |> Map.update!(:peers, &Map.delete(&1, announce))
    |> put_tracker_retry_after(announce, timeout_seconds)
    |> dec_tier_batch(tier_index)
  end

  # BEP 3 `min interval` is the answering tracker's rule: "do not re-announce to
  # me more often than this". It says nothing about the other trackers of the
  # torrent. It used to be stored once per torrent and applied as the floor of
  # the whole announce loop, so a single tracker answering `min interval: 1800`
  # held a torrent with one connected peer to one announce round per 30 minutes
  # across all 21 trackers, while its siblings re-announced every 30 s. Now it
  # holds back that tracker only, through the same per-tracker deadline a
  # failure uses; the loop's own floor comes from `global_min_interval_sec/1`.
  #
  # A tracker that names no `min interval` still gets the generic floor. The
  # loop's own floor starts only once some tracker returned peers, so without
  # this one an empty answer let every refresh tick announce to it again.
  @spec hold_tracker_for_min_interval(%__MODULE__{}, String.t(), term()) :: %__MODULE__{}
  defp hold_tracker_for_min_interval(state, announce, min_interval)
       when is_integer(min_interval) and min_interval > @announce_floor_sec,
       do: put_tracker_retry_after(state, announce, min_interval)

  defp hold_tracker_for_min_interval(state, announce, _min_interval),
    do: put_tracker_retry_after(state, announce, @announce_floor_sec)

  # Under target, every tracker's own `min interval` is enforced per tracker (see
  # above), so the loop only keeps the generic floor. At target the loop runs on
  # the tracker's `interval` anyway, and the last answer's `min interval` stays a
  # floor for it, as before.
  @spec global_min_interval_sec(%__MODULE__{}) :: pos_integer()
  defp global_min_interval_sec(%__MODULE__{hash: hash} = state) do
    if Swarm.count(hash) < @swarm_target_peers do
      @announce_floor_sec
    else
      state.tracker_min_interval_sec || @announce_floor_sec
    end
  end

  @spec put_tracker_retry_after(%__MODULE__{}, String.t(), non_neg_integer()) :: %__MODULE__{}
  defp put_tracker_retry_after(%__MODULE__{} = state, announce, timeout_seconds) do
    deadline_ms = System.monotonic_time(:millisecond) + timeout_seconds * 1_000
    put_in(state.retry_after_ms[announce], deadline_ms)
  end

  # A tier had no live trackers to contact (all disabled or BEP-48 dead scrape).
  # Hop to the next tier immediately because no announce was sent. After a full
  # ring, under-target discovery backs off ~30 s while an at-target swarm uses
  # its normal tracker interval.
  @spec dead_tier_advance_sec(%__MODULE__{}, non_neg_integer()) :: non_neg_integer()
  defp dead_tier_advance_sec(%__MODULE__{hash: hash} = state, tier_index) do
    next = next_tier_index(state.tiers, tier_index)

    cond do
      Swarm.count(hash) < @swarm_target_peers and next != 0 ->
        0

      Swarm.count(hash) < @swarm_target_peers ->
        @under_target_announce_sec

      next != 0 ->
        0

      true ->
        parallel_tier_reschedule_sec(state, Tracker.default_interval())
    end
  end

  # Reschedule after a parallel batch yields no peers (all trackers failed).
  # Under swarm target, keep cycling on the short cadence regardless of the
  # tracker's failure timeout; at target, honour tracker interval / fallback.
  @spec parallel_tier_reschedule_sec(%__MODULE__{}, non_neg_integer()) :: non_neg_integer()
  defp parallel_tier_reschedule_sec(%__MODULE__{hash: hash} = state, fallback_sec) do
    connected = Swarm.count(hash)
    min_sec = global_min_interval_sec(state)

    cond do
      connected < @swarm_target_peers ->
        max(min_sec, @under_target_announce_sec)

      is_integer(state.tracker_interval_sec) and state.tracker_interval_sec > 0 ->
        max(min_sec, state.tracker_interval_sec)

      true ->
        max(min_sec, fallback_sec)
    end
  end

  # After a failed parallel batch with zero peers, hop to the next tier
  # immediately. Under target this preserves the CGNAT fan-out cadence; at
  # target it implements BEP-order backup failover. Wrapping to tier 0 backs
  # off so a completely dead announce-list is not hammered.
  @spec parallel_tier_failure_advance_sec(%__MODULE__{}, non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp parallel_tier_failure_advance_sec(
         %__MODULE__{hash: hash} = state,
         tier_index,
         fallback_sec
       ) do
    next = next_tier_index(state.tiers, tier_index)

    cond do
      Swarm.count(hash) < @swarm_target_peers and next != 0 ->
        0

      Swarm.count(hash) < @swarm_target_peers ->
        @under_target_announce_sec

      next != 0 ->
        0

      true ->
        parallel_tier_reschedule_sec(state, fallback_sec)
    end
  end

  # CGNAT / peer-starved torrents: cap each parallel announce Task at ~15 s so a
  # single dead tracker cannot hold a `tier_batches` slot for the 5 min HTTP
  # default or the full BEP 15 UDP ladder. At/over swarm target, keep the
  # long BEP-friendly budgets in `Tracker.request!/4`.
  @spec tracker_request_opts_for(%__MODULE__{}) :: Tracker.request_opts()
  defp tracker_request_opts_for(%__MODULE__{hash: hash}) do
    if Swarm.count(hash) < @swarm_target_peers do
      Tracker.fast_fail_request_opts()
    else
      []
    end
  end

  @spec batch_announce_interval(%__MODULE__{}) :: non_neg_integer()
  defp batch_announce_interval(%__MODULE__{} = state), do: tracker_announce_interval_sec(state)

  @spec tracker_announce_interval_sec(%__MODULE__{}) :: pos_integer()
  defp tracker_announce_interval_sec(%__MODULE__{hash: hash} = state) do
    connected = Swarm.count(hash)
    min_sec = global_min_interval_sec(state)

    cond do
      connected < @swarm_target_peers ->
        max(min_sec, @under_target_announce_sec)

      is_integer(state.tracker_interval_sec) and state.tracker_interval_sec > 0 ->
        max(min_sec, state.tracker_interval_sec)

      true ->
        max(min_sec, Tracker.default_interval())
    end
  end

  @spec dht_lookup_interval_sec(%__MODULE__{}) :: pos_integer()
  defp dht_lookup_interval_sec(%__MODULE__{hash: hash}) do
    connected = Swarm.count(hash)

    cond do
      connected < @dht_critical_threshold -> @dht_critical_sec
      connected < @swarm_target_peers -> @dht_floor_sec
      true -> @dht_interval_sec
    end
  end

  @spec maybe_refresh_under_target(%__MODULE__{}) :: %__MODULE__{}
  defp maybe_refresh_under_target(%__MODULE__{hash: hash} = state) do
    if Swarm.count(hash) < @swarm_target_peers do
      state
      |> maybe_schedule_tracker_announce()
      |> maybe_schedule_dht_lookup()
    else
      state
    end
  end

  @spec maybe_schedule_tracker_announce(%__MODULE__{}) :: %__MODULE__{}
  defp maybe_schedule_tracker_announce(%__MODULE__{tiers: [], tier_batches: batches} = state)
       when map_size(batches) == 0,
       do: state

  defp maybe_schedule_tracker_announce(
         %__MODULE__{tier_batches: batches, tier_index: tier_index} = state
       )
       when map_size(batches) == 0 do
    now = System.monotonic_time(:millisecond)

    if tracker_announce_allowed?(state, now) == :ok and any_tier_announcable?(state, now) do
      send(self(), {:parallel_announce, tier_index})
    end

    state
  end

  defp maybe_schedule_tracker_announce(state), do: state

  @spec maybe_schedule_dht_lookup(%__MODULE__{}) :: %__MODULE__{}
  defp maybe_schedule_dht_lookup(%__MODULE__{} = state) do
    if dht_allowed?(state) and not dht_request_pending?(state) do
      now = System.monotonic_time(:millisecond)

      if dht_lookup_allowed?(state, now) == :ok do
        send(self(), :dht_lookup)
      end
    end

    state
  end

  @spec dht_request_pending?(%__MODULE__{}) :: boolean()
  defp dht_request_pending?(%__MODULE__{requests: requests}) do
    Enum.any?(requests, fn
      {_ref, {:dht, _hash}} -> true
      _ -> false
    end)
  end

  @spec schedule_parallel_announce(%__MODULE__{}, non_neg_integer(), non_neg_integer()) :: :ok
  # Interval 0 = hop now (dead-tier skip or failed batch under swarm target).
  # Must not be dropped — callers rely on immediate send to reach tier 1+ when
  # tier 0 is dead (e.g. defunct rarbg nxdomain).
  defp schedule_parallel_announce(_state, tier_index, 0) do
    send(self(), {:parallel_announce, tier_index})
    :ok
  end

  defp schedule_parallel_announce(state, tier_index, timeout_seconds) do
    jitter_ms =
      :erlang.phash2({state.hash, tier_index, System.monotonic_time()})
      |> rem(max(div(timeout_seconds * 100, 1), 1))

    arm_parallel_announce(tier_index, timeout_seconds * 1_000 + jitter_ms)
  end

  # At most one pending timer per tier. Each fired `:parallel_announce` arms the
  # next one, and a refresh starts a round of its own, so without this every
  # refresh added one more endless chain of announces. The earlier deadline wins:
  # rearming can never push an announce back.
  @spec arm_parallel_announce(non_neg_integer(), non_neg_integer()) :: :ok
  defp arm_parallel_announce(tier_index, delay_ms) do
    timers = Process.get(@announce_timers_key, %{})
    pending = Map.get(timers, tier_index)
    remaining = is_reference(pending) and Process.read_timer(pending)

    unless is_integer(remaining) and remaining <= delay_ms do
      if is_reference(pending), do: Process.cancel_timer(pending)
      timer = send_after(self(), {:parallel_announce, tier_index}, delay_ms)
      Process.put(@announce_timers_key, Map.put(timers, tier_index, timer))
    end

    :ok
  end

  @spec next_tier_index([list()], non_neg_integer()) :: non_neg_integer()
  defp next_tier_index(tiers, tier_index) do
    if tier_index + 1 < length(tiers), do: tier_index + 1, else: 0
  end

  # Under swarm target, skip consecutive tiers whose trackers are all session-
  # disabled or BEP-48 dead-scrape without dispatching announce Tasks — each
  # dead hop used to cost one mailbox turn and (worse) a 30 s wait when an
  # earlier tier returned peers=[] and stamped last_tracker_announce_ms.
  @spec resolve_announcable_tier(%__MODULE__{}, non_neg_integer()) ::
          {%__MODULE__{}, non_neg_integer(), :live | :ring_exhausted}
  defp resolve_announcable_tier(%__MODULE__{hash: hash, tiers: tiers} = state, start_index) do
    tier_count = length(tiers)
    now = System.monotonic_time(:millisecond)

    cond do
      tier_count == 0 ->
        {state, start_index, :ring_exhausted}

      Swarm.count(hash) >= @swarm_target_peers ->
        {Map.put(state, :tier_index, start_index), start_index, :live}

      tier_announcable?(state, start_index, now) ->
        {Map.put(state, :tier_index, start_index), start_index, :live}

      true ->
        do_skip_dead_tiers(state, start_index, start_index, 0, now, tier_count)
    end
  end

  @spec do_skip_dead_tiers(
          %__MODULE__{},
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {%__MODULE__{}, non_neg_integer(), :live | :ring_exhausted}
  defp do_skip_dead_tiers(state, start_index, tier_index, hops, now_ms, tier_count) do
    next = next_tier_index(state.tiers, tier_index)

    cond do
      tier_announcable?(state, next, now_ms) ->
        {Map.put(state, :tier_index, next), next, :live}

      hops + 1 >= tier_count ->
        {state, tier_index, :ring_exhausted}

      true ->
        do_skip_dead_tiers(state, start_index, next, hops + 1, now_ms, tier_count)
    end
  end

  @spec tier_announcable?(%__MODULE__{}, non_neg_integer(), non_neg_integer()) :: boolean()
  defp tier_announcable?(%__MODULE__{tiers: tiers} = state, tier_index, now_ms) do
    case Enum.fetch(tiers, tier_index) do
      {:ok, tier} -> announcable_trackers_in_tier(state, tier, now_ms) != []
      :error -> false
    end
  end

  @spec any_tier_announcable?(%__MODULE__{}, integer()) :: boolean()
  defp any_tier_announcable?(%__MODULE__{tiers: tiers} = state, now_ms),
    do: Enum.any?(tiers, &(announcable_trackers_in_tier(state, &1, now_ms) != []))

  @spec announcable_trackers_in_tier(%__MODULE__{}, [String.t()], non_neg_integer()) ::
          [String.t()]
  defp announcable_trackers_in_tier(%__MODULE__{} = state, tier, now_ms) do
    Enum.filter(tier, fn url ->
      not MapSet.member?(state.disabled, url) and
        tracker_retry_ready?(state, url, now_ms) and tracker_alive?(state, url, now_ms)
    end)
  end

  @spec tracker_retry_ready?(%__MODULE__{}, String.t(), integer()) :: boolean()
  defp tracker_retry_ready?(%__MODULE__{retry_after_ms: retry_after_ms}, announce, now_ms) do
    case Map.get(retry_after_ms, announce) do
      nil -> true
      deadline_ms -> now_ms >= deadline_ms
    end
  end

  # After the last in-flight tracker Task in a fan-out wave completes with no peers,
  # schedule the next wave from the tier after fanout_high_tier (not serially from
  # the tier that just finished — other tiers in the wave may still be running).
  @spec maybe_continue_fanout_wave(%__MODULE__{}, non_neg_integer()) :: %__MODULE__{}
  defp maybe_continue_fanout_wave(%__MODULE__{} = state, completed_tier) do
    if map_size(state.tier_batches) == 0 and starved_with_no_tracker_peers?(state) do
      anchor = state.fanout_high_tier || completed_tier
      next = next_tier_index(state.tiers, anchor)
      interval = parallel_tier_failure_advance_sec(state, anchor, @under_target_announce_sec)
      schedule_parallel_announce(state, next, interval)
    end

    state
  end

  @spec reschedule_same_tier_after_batch?(%__MODULE__{}) :: boolean()
  defp reschedule_same_tier_after_batch?(%__MODULE__{hash: hash} = state) do
    not (Swarm.count(hash) < @swarm_target_peers and tracker_peers_empty?(state))
  end

  @spec starved_with_no_tracker_peers?(%__MODULE__{}) :: boolean()
  defp starved_with_no_tracker_peers?(%__MODULE__{hash: hash} = state) do
    Swarm.count(hash) < @swarm_target_peers and tracker_peers_empty?(state)
  end

  @spec maybe_stamp_last_tracker_announce(%__MODULE__{}, Tracker.Response.t(), non_neg_integer()) ::
          %__MODULE__{}
  defp maybe_stamp_last_tracker_announce(%__MODULE__{} = state, response, now_ms) do
    if response.peers != [] do
      Map.put(state, :last_tracker_announce_ms, now_ms)
    else
      state
    end
  end

  @spec mark_tier_batch_success(%__MODULE__{}, non_neg_integer(), [Peer.t()]) :: %__MODULE__{}
  defp mark_tier_batch_success(state, _tier_index, []), do: state

  defp mark_tier_batch_success(%__MODULE__{} = state, tier_index, [_peer | _rest]) do
    Map.update!(state, :tier_batch_successes, &MapSet.put(&1, tier_index))
  end

  @spec schedule_pex(pid(), pos_integer()) :: reference()
  defp schedule_pex(pid, ms), do: send_after(pid, :pex_broadcast, ms)

  @spec maybe_broadcast_pex(%__MODULE__{}) :: %__MODULE__{}
  defp maybe_broadcast_pex(%__MODULE__{private?: true} = state), do: state

  defp maybe_broadcast_pex(%__MODULE__{hash: hash} = state) do
    current =
      try do
        live = Peer.UtPex.snapshot_map(hash)

        {current, _drained} =
          Outbound.prepare_current(hash, live,
            supplement_recent?: true,
            drain_recent?: true
          )

        current
      catch
        :exit, _ -> state.pex_snapshot
      end

    apply_pex_snapshot_delta(state, current)
  end

  @spec apply_pex_snapshot_delta(%__MODULE__{}, map()) :: %__MODULE__{}
  defp apply_pex_snapshot_delta(%__MODULE__{hash: hash} = state, current) do
    # Always fan the snapshot out on the minute tick. A controller may still
    # have capped spillover even when the torrent-global live set is unchanged;
    # its per-connection sent map makes an unchanged tick a cheap no-op.
    _ = Peer.UtPex.broadcast_snapshot(hash, current)
    %{state | pex_snapshot: current}
  end

  # BEP 12: on success, move the working tracker to the front of its tier.
  # Parallel responses can arrive after an earlier success already reordered
  # the tier, so identity must be the announce URL rather than its launch index.
  @spec promote_tracker(%__MODULE__{}, non_neg_integer(), String.t()) :: %__MODULE__{}
  defp promote_tracker(%__MODULE__{tiers: tiers} = state, tier_index, announce) do
    case Enum.fetch(tiers, tier_index) do
      {:ok, tier} ->
        case Enum.split_while(tier, &(&1 != announce)) do
          {before, [^announce | remaining]} ->
            promoted_tier = [announce | before ++ remaining]
            put_in(state, [Access.key!(:tiers), Access.at(tier_index)], promoted_tier)

          {_before, []} ->
            state
        end

      :error ->
        state
    end
  end

  @spec parse_retry_in_seconds(binary()) :: non_neg_integer() | nil
  defp parse_retry_in_seconds(str) do
    case String.split(str, ~r"[^0-9]", parts: 2) do
      [<<>>, _] -> nil
      [number, _] -> String.to_integer(number)
      [number] -> String.to_integer(number)
      _ -> nil
    end
  end

  @spec retry_interval_seconds(term()) :: non_neg_integer()
  defp retry_interval_seconds(retry_in) when is_integer(retry_in) and retry_in >= 0, do: retry_in

  defp retry_interval_seconds(retry_in) when retry_in in ["never", :never], do: 0

  defp retry_interval_seconds(retry_in) when is_binary(retry_in) do
    case parse_retry_in_seconds(retry_in) do
      nil -> Tracker.default_failure_interval()
      n -> n
    end
  end

  defp retry_interval_seconds(_), do: Tracker.default_failure_interval()

  # Logged from `parallel_tracker_error/4`, where the request ref has been
  # resolved back to its announce URL. The previous "request failure reason: …"
  # line carried neither the info_hash nor the tracker, so nothing in it could
  # be acted on — worst for the tracker's own bencoded `failure reason` text,
  # which asks the *user* to do something ("Please redownload the torrent…")
  # about a torrent it never named.
  @spec log_tracker_failure(Torrent.hash(), String.t(), term()) :: :ok
  defp log_tracker_failure(hash, announce, :model_not_ready) do
    # Not a tracker failure: nothing was sent because this torrent's own
    # counters weren't registered yet. Retried shortly; debug only.
    Logger.debug(
      "[tracker_announce] deferred hash=#{Torrent.hex_encoded_hash(hash)} " <>
        "announce=#{announce} reason=model_not_ready"
    )
  end

  defp log_tracker_failure(hash, announce, reason) do
    message =
      "[tracker] announce_failed hash=#{Torrent.hex_encoded_hash(hash)} " <>
        "announce=#{announce} reason=#{inspect(reason)}"

    # Dead public trackers are the common case in real announce-lists and BEP 12
    # already fails over tiers, so only unexpected reasons warn — otherwise
    # server.log is unreadable under CGNAT churn. An unexpected reason warns once
    # per tracker and reason for this torrent session: a tracker's own `failure
    # reason` is usually permanent ("PID system is active and pid was not found"
    # was repeated every ~6 min for each of nine torrents), and saying it again
    # tells the user nothing new.
    if expected_tracker_failure_reason?(reason) or not first_warning?(announce, reason) do
      Logger.debug(message)
    else
      Logger.warning(message)
    end
  end

  # Announce is one process per torrent, so its dictionary is exactly the
  # per-torrent-session scope (the same mechanism `Torrent.Controller` uses for
  # its pending wake).
  @spec first_warning?(String.t(), term()) :: boolean()
  defp first_warning?(announce, reason) do
    key = {:tracker_failure_warned, announce, reason}

    if Process.get(key) do
      false
    else
      Process.put(key, true)
      true
    end
  end

  # BEP 48 scrape is an optional side channel; its failure never blocks announce,
  # so it stays at :debug regardless of reason.
  @spec log_scrape_failure(Torrent.hash(), String.t(), term()) :: :ok
  defp log_scrape_failure(hash, announce, reason) do
    Logger.debug(
      "[tracker] scrape_failed hash=#{Torrent.hex_encoded_hash(hash)} " <>
        "announce=#{announce} reason=#{inspect(reason)}"
    )
  end

  @doc false
  @spec expected_tracker_failure_reason?(term()) :: boolean()
  def expected_tracker_failure_reason?(reason)
      when reason in [
             :timeout,
             :nxdomain,
             :connect_timeout,
             :econnrefused,
             :closed,
             :enetunreach,
             :ehostunreach,
             :eaddrnotavail
           ],
      do: true

  def expected_tracker_failure_reason?({:nxdomain, _}), do: true

  # We probed an address family the tracker does not serve (BEP 7 bound source of
  # one family, destination of the other); the other family carries the answer.
  def expected_tracker_failure_reason?({:bind_family_mismatch, _family}), do: true

  # HTTPoison surfaces hackney's connect timeout as the `gen_statem` call that
  # timed out, not as a bare `:timeout`, so the connect-timeout case this list
  # exists to cover never matched and every one of them warned instead.
  def expected_tracker_failure_reason?({:timeout, {:gen_statem, :call, _}}), do: true

  # The endpoint answered, but not as a working tracker: 404 (gone), 403
  # (private/banned without a passkey) and Cloudflare's origin 5xx (521 "web
  # server is down") are all routine in a public announce-list, and the
  # per-tracker retry cooldown already spaces the retries. A bencoded
  # `failure reason` string is deliberately not covered — that is the tracker
  # speaking BEP 3 to us and can be actionable.
  def expected_tracker_failure_reason?({:http_status, status})
      when is_integer(status) and status >= 400,
      do: true

  def expected_tracker_failure_reason?(_), do: false

  @spec extract_tiers(map()) :: [list(String.t())]
  defp extract_tiers(%{"announce-list" => tiers}) when is_list(tiers) do
    tiers
    |> Enum.map(&normalize_tier/1)
    |> Enum.reject(&(&1 == []))
  end

  defp extract_tiers(%{"announce" => x}), do: [[x]]

  defp extract_tiers(%{"nodes" => nodes}) when is_list(nodes) do
    bootstrap_torrent_nodes(%{"nodes" => nodes})
    []
  end

  defp extract_tiers(_), do: []

  @spec normalize_tier(term()) :: [String.t()]
  defp normalize_tier(tier) when is_list(tier), do: Enum.map(tier, &to_string/1)
  defp normalize_tier(tier) when is_binary(tier), do: [tier]
  defp normalize_tier(_), do: []

  defp merged_peers(%__MODULE__{
         hash: hash,
         peers: peers_map,
         dht_peers: dht_peers,
         dht_round_peers: dht_round_peers,
         seed_peers: seed_peers
       }) do
    tracker_peers =
      peers_map
      |> Map.values()
      |> List.flatten()

    listen_port = Acceptor.port()

    merged =
      (tracker_peers ++ dht_peers ++ dht_round_peers ++ seed_peers)
      |> Enum.uniq_by(&{&1.ip, &1.port})
      |> Enum.reject(&Handshakes.local_endpoint?(&1.ip, &1.port, listen_port))

    if merged != [] do
      Logger.debug(
        "[peer_discovery] peers_merged hash=#{Torrent.hex_encoded_hash(hash)} count=#{length(merged)}"
      )
    end

    merged
  end

  @spec merge_dht_round_peers(%__MODULE__{}, [Peer.t()]) :: %__MODULE__{}
  defp merge_dht_round_peers(%__MODULE__{dht_round_peers: existing} = state, peers) do
    merged = Enum.uniq_by(existing ++ peers, &{&1.ip, &1.port})
    %{state | dht_round_peers: merged}
  end

  @spec maybe_finish_dht_round(%__MODULE__{}) :: %__MODULE__{}
  defp maybe_finish_dht_round(%__MODULE__{} = state) do
    if dht_request_pending?(state), do: state, else: finish_dht_round(state)
  end

  @spec finish_dht_round(%__MODULE__{}) :: %__MODULE__{}
  defp finish_dht_round(%__MODULE__{dht_round_peers: []} = state) do
    if dht_allowed?(state), do: send_after(self(), :dht_lookup, dht_retry_ms(state))
    state
  end

  defp finish_dht_round(%__MODULE__{hash: hash, dht_round_peers: peers} = state) do
    Logger.debug(
      "dht get_peers ok hash=#{Torrent.hex_encoded_hash(hash)} peers=#{length(peers)} connected=#{Swarm.count(hash)}"
    )

    state = %{state | dht_peers: peers, dht_round_peers: []}

    if dht_allowed?(state) do
      announce_dht_hashes(state)
      send_after(self(), :dht_lookup, dht_retry_ms(state))
    end

    state
  end

  @spec maybe_handshake_dht_peers(%__MODULE__{}, [Peer.t()]) :: :ok
  defp maybe_handshake_dht_peers(%__MODULE__{hash: hash} = state, peers) do
    if peers != [] and dht_allowed?(state) and Model.get(hash, :peer_status) != :seed do
      Acceptor.handshakes(peers, hash)
    end

    :ok
  end

  @spec dht_hashes(%__MODULE__{}) :: [Torrent.hash()]
  defp dht_hashes(%__MODULE__{dht_hashes: [], hash: hash}), do: [hash]
  defp dht_hashes(%__MODULE__{dht_hashes: hashes}), do: hashes

  @spec announce_dht_hashes(%__MODULE__{}) :: :ok
  defp announce_dht_hashes(%__MODULE__{dht_module: dht_module} = state) do
    Enum.each(dht_hashes(state), fn hash ->
      _ignored = dht_module.announce(hash, Acceptor.port())
    end)

    :ok
  end

  @spec bootstrap_torrent_nodes(map()) :: :ok
  defp bootstrap_torrent_nodes(%{"nodes" => nodes}) when is_list(nodes) do
    Enum.each(nodes, fn
      [host, port] when is_binary(host) and is_integer(port) ->
        seed_dht_host(host, port)

      _ ->
        :ok
    end)
  end

  defp bootstrap_torrent_nodes(_), do: :ok

  @spec seed_dht_host(String.t(), :inet.port_number()) :: :ok
  defp seed_dht_host(host, port) do
    case :inet.gethostbyname(String.to_charlist(host)) do
      {:ok, {:hostent, _name, _aliases, _type, _len, [ip | _]}} ->
        _ignored = DHT.seed_node(ip, port)

      _ ->
        :ok
    end
  end

  @spec dht_retry_ms(%__MODULE__{}) :: pos_integer()
  defp dht_retry_ms(%__MODULE__{hash: hash} = state) do
    # Prev: hard-coded 5 min even when the swarm sat below target. One completed
    # (or errored) lookup would then leave the next retry timer at 5 min while
    # the torrent starved for peers. Align with `dht_lookup_interval_sec` so
    # critical / under-target torrents retry on the same cadence as scheduled
    # lookups; floor at 60 s so a persistently broken DHT infra isn't hammered.
    base = max(dht_lookup_interval_sec(state), 60) * 1_000

    jitter =
      :erlang.phash2({hash, System.monotonic_time()})
      |> rem(max(div(base, 10), 1))

    base + jitter
  end

  @spec log_tracker_success(Torrent.hash(), String.t(), Tracker.Response.t()) :: :ok
  defp log_tracker_success(hash, announce, %Tracker.Response{} = response) do
    Logger.debug(
      "tracker announce ok hash=#{Torrent.hex_encoded_hash(hash)} tracker=#{announce} peers=#{length(response.peers)} seeders=#{response.complete} leechers=#{response.incomplete}"
    )
  end

  @spec dht_allowed?(%__MODULE__{}) :: boolean()
  defp dht_allowed?(%__MODULE__{private?: true}), do: false
  defp dht_allowed?(_), do: DHT.enabled?()

  @spec pex_allowed?(%__MODULE__{}) :: boolean()
  defp pex_allowed?(%__MODULE__{private?: true}), do: false
  defp pex_allowed?(_), do: true

  # BEP 48 — a tracker is "alive" for this info_hash unless a recent scrape
  # explicitly told us there are 0 seeders AND 0 leechers. Anything else
  # (positive counts, no scrape yet, stale scrape, scrape failure, tracker
  # doesn't support scrape) → treat as alive and let the announce proceed.
  @spec tracker_alive?(%__MODULE__{}, String.t(), non_neg_integer()) :: boolean()
  defp tracker_alive?(%__MODULE__{scrape_stats: stats}, announce, now_ms) do
    case Map.get(stats, announce) do
      %{seeders: 0, leechers: 0, ts_ms: ts} when now_ms - ts < @scrape_ttl_ms -> false
      _ -> true
    end
  end

  # Periodic scrape tick — fan out one BEP 48 scrape per unique announce URL
  # under this torrent's tiers. Deliberately skips URLs that are `disabled`
  # (dead DNS / not-a-tracker) or already flagged `%{unsupported: true}` (scrape
  # returned `retry_in: "never"` previously). Scrape refs are stored under
  # `{:scrape, announce}` in `requests` so the Tracker.Error handlers can tell
  # scrape failures from announce failures.
  @spec start_scrapes(%__MODULE__{}) :: %__MODULE__{}
  defp start_scrapes(%__MODULE__{tiers: [], scrape_stats: _} = state), do: state

  defp start_scrapes(%__MODULE__{hash: hash, tiers: tiers, disabled: disabled} = state) do
    urls =
      tiers
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.reject(fn url ->
        MapSet.member?(disabled, url) or scrape_unsupported?(state, url)
      end)

    if urls == [] do
      state
    else
      Logger.debug(
        "[tracker_scrape] tick hash=#{Torrent.hex_encoded_hash(hash)} urls=#{length(urls)}"
      )

      requests =
        Enum.reduce(urls, state.requests, fn announce, acc ->
          %Task{ref: ref} =
            Task.Supervisor.async_nolink(Requests, Tracker, :scrape, [announce, hash])

          Map.put(acc, ref, {:scrape, announce})
        end)

      %{state | requests: requests, last_scrape_ms: System.monotonic_time(:millisecond)}
    end
  end

  @spec scrape_unsupported?(%__MODULE__{}, String.t()) :: boolean()
  defp scrape_unsupported?(%__MODULE__{scrape_stats: stats}, announce) do
    case Map.get(stats, announce) do
      %{unsupported: true} -> true
      _ -> false
    end
  end
end
