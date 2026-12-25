defmodule Peer.ConnectionManager do
  @moduledoc false

  use GenServer
  use Via

  import Process, only: [send_after: 3]

  alias Acceptor.Connection.Handshakes
  alias Peer.ConnectionManager.Queue, as: DialQueue
  alias Torrent.Swarm

  require Logger

  # @target_connected must stay strictly below @swarm_cap. Both `handle_info(:tick)`
  # and `handle_info({:dial_done, ...})` gate peer-refresh/replenish on
  # `connected < @target_connected`; if target ≥ cap those branches fire every
  # single tick (since connected can never exceed cap), turning "keep the swarm
  # topped up" into "hammer the trackers/DHT forever". Target=50 gives a small
  # hysteresis band 50..60 where we stop asking for more candidates.
  @target_connected 50
  @swarm_cap 60
  @default_batch 40
  @escalated_batch 50
  # A dial batch resolves only when its slowest endpoint does, and one endpoint
  # can hold a slot for the full connect + handshake budget (~55s). Blocking the
  # next batch on that made acquisition crawl exactly where it hurts: a starved
  # torrent whose queue is all IPv4 gets a 4-endpoint probe batch, so it managed
  # four dials per minute against a ~1% CGNAT success rate. Overlapping batches
  # decouple the rate from the slowest peer; the caps below keep the socket cost
  # bounded (a batch already runs at most 20 concurrent connects internally).
  @max_in_flight_dials 40
  @max_dial_batches 3
  # A complete torrent dials only to find peers to upload to. It has nothing to
  # gain from the leecher's starvation policy (escalation reads its download
  # speed, which is 0 for a seed, as "starving"): measured on 17 seeding torrents,
  # every manager kept 3 batches / ~40 endpoints in flight for hours, the busiest
  # ~195k reductions/s, with a short-lived uTP connection per attempt. So a seed
  # dials one small batch at a time, at the normal cadence, and never to a peer
  # that is itself known to be a seed (it can take nothing from us).
  @seed_batch 8
  @seed_max_dial_batches 1
  @normal_interval_ms 3_000
  @escalated_interval_ms 1_000
  @low_speed_bytes_per_sec 32_768
  @low_connected_threshold 12
  @evict_batch 5
  @snub_evict_batch 2
  # At most one snub batch per interval — avoids churning seeders that just
  # connected and have not yet unchoked / delivered their first block.
  @snub_min_interval_ms 10_000
  @zero_upload_grace_ms 60_000
  @useless_grace_ms 30_000
  @snub_grace_ms 60_000
  # Unchoked but no block data for this long → snub (libtorrent-style). Shorter
  # than @snub_grace_ms so we drop stallers before the wall-clock zero-byte path.
  @idle_unchoked_snub_ms 30_000
  # A seeder is normally exempt from the snub below (see snub_exempt?/2), because
  # on a thin swarm it may be the only source we have. That exemption stops being
  # a kindness once other peers are demonstrably delivering: an unchoked seed that
  # is sitting on our requests and sending nothing then only occupies a connection
  # slot and a few blocks. This many OTHER peers must have delivered a block within
  # the idle window before it applies; below it, the sole/few sources stay safe.
  @plentiful_productive_sources 4

  @spec start_link(Torrent.hash()) :: GenServer.on_start()
  def start_link(hash) do
    GenServer.start_link(__MODULE__, hash, name: via(hash))
  end

  @spec offer_peers(Torrent.hash(), [Peer.t()]) :: :ok
  def offer_peers(hash, peers) when is_list(peers) do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:offer, peers, :discovery})
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec offer_peers_from_pex(Torrent.hash(), binary(), [Peer.t()]) :: :ok
  def offer_peers_from_pex(hash, pex_source, peers)
      when is_binary(hash) and byte_size(hash) == 20 and is_list(peers) and
             is_binary(pex_source) and byte_size(pex_source) == 20 do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:offer_pex, pex_source, peers})
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec revoke_pex_peers(Torrent.hash(), binary(), [Peer.t()]) :: :ok
  def revoke_pex_peers(hash, pex_source, dropped)
      when is_binary(hash) and byte_size(hash) == 20 and is_list(dropped) and
             is_binary(pex_source) and byte_size(pex_source) == 20 do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:revoke_pex, pex_source, dropped})
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec apply_pex_delta(Torrent.hash(), binary(), [Peer.t()], [Peer.t()]) :: :ok
  def apply_pex_delta(hash, pex_source, added, dropped)
      when is_binary(hash) and byte_size(hash) == 20 and is_list(added) and is_list(dropped) and
             is_binary(pex_source) and byte_size(pex_source) == 20 do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:pex_delta, pex_source, added, dropped})
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  @spec prioritize_dial_queue(Torrent.hash(), [Peer.t()]) :: [Peer.t()]
  def prioritize_dial_queue(hash, peers) when is_list(peers) do
    # Order: productive (delivered bytes this session) → BEP 11 PEX seed bit →
    # rest. Queue is a Map keyed by `{ip,port}` so iteration order is undefined;
    # scarce outbound dial slots (CGNAT ~1.3% v4) must hit known-good endpoints
    # and likely seeders before random leechers from merged offer batches.
    Enum.sort_by(peers, fn %Peer{ip: ip, port: port, seed: seed} ->
      {not Peer.DialBackoff.productive?(hash, ip, port), seed != true}
    end)
  end

  @spec kick(Torrent.hash()) :: :ok
  def kick(hash) do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> GenServer.cast(pid, :dial_now)
    end
  catch
    :exit, _ -> :ok
  end

  @impl GenServer
  def init(hash) do
    send_after(self(), :tick, @normal_interval_ms)
    # nil = never snubbed; monotonic ms can be negative so 0 is not a safe sentinel.
    # `dialing?` is a hard stop on starting anything new; `in_flight`/`batches`
    # are the running cost the caps are enforced against.
    {:ok,
     %{
       hash: hash,
       queue: %{},
       dialing?: false,
       dial_task: nil,
       in_flight: MapSet.new(),
       batches: 0,
       dial_tasks: [],
       last_snub_ms: nil
     }}
  end

  @impl GenServer
  def handle_cast({:offer, peers, source}, state) when is_list(peers) do
    queue = DialQueue.offer(state.queue, peers, source, offer_opts(state))
    maybe_continue_dial(state, queue, peers != [])
  end

  def handle_cast({:offer_pex, pex_source, peers}, state) when is_list(peers) do
    queue = DialQueue.offer(state.queue, peers, {:pex, pex_source}, offer_opts(state))
    maybe_continue_dial(state, queue, peers != [])
  end

  def handle_cast({:revoke_pex, pex_source, dropped}, state) when is_list(dropped) do
    queue = DialQueue.revoke_pex(state.queue, pex_source, dropped)
    {:noreply, %{state | queue: queue}}
  end

  def handle_cast({:pex_delta, pex_source, added, dropped}, state) do
    # One mailbox operation prevents handle_continue(:dial) from selecting a
    # just-dropped endpoint between separate offer/revoke casts.
    queue =
      state.queue
      |> DialQueue.revoke_pex(pex_source, dropped)
      |> then(fn q -> DialQueue.offer(q, added, {:pex, pex_source}, offer_opts(state)) end)

    maybe_continue_dial(state, queue, added != [])
  end

  def handle_cast(:dial_now, state) do
    {:noreply, state, {:continue, :dial}}
  end

  @impl GenServer
  def handle_continue(:dial, %{dialing?: true} = state), do: {:noreply, state}

  def handle_continue(:dial, %{hash: hash} = state) do
    # Single Swarm.count/1 per entry point — was called 4× per tick when the
    # queue was non-empty (via tick_interval → escalate?, via batch_size →
    # escalate?, plus the direct check here). Now hoisted and threaded through.
    connected = Swarm.count(hash)
    maybe_dial(state, connected)
  end

  @impl GenServer
  def handle_info(:tick, %{hash: hash} = state) do
    connected = Swarm.count(hash)
    send_after(self(), :tick, tick_interval(hash, connected))
    handle_tick(state, hash, connected)
  end

  @impl GenServer
  def handle_info({:dial_done, selected_keys, results}, %{hash: hash} = state) do
    connected = Swarm.count(hash)
    record_failures(hash, results, connected)

    state = release_dial_batch(state, selected_keys, results)

    maybe_replenish_discovery(state, connected)

    maybe_dial(state, connected)
  end

  # An endpoint that failed stays queued so backoff ordering decides when to retry
  # it; the rest resolved and leave the queue with the batch. Freeing the slots is
  # what lets the next batch start, so it happens whatever the results were.
  defp release_dial_batch(state, selected_keys, {_ok, _failures, failed_peers}) do
    failed_keys = MapSet.new(failed_peers, fn {p, _} -> {p.ip, p.port} end)
    keys_to_drop = Enum.reject(selected_keys, &MapSet.member?(failed_keys, &1))
    batches = max(state.batches - 1, 0)

    %{
      state
      | queue: Map.drop(state.queue, keys_to_drop),
        in_flight: MapSet.difference(state.in_flight, MapSet.new(selected_keys)),
        batches: batches,
        dial_tasks: Enum.filter(state.dial_tasks, &Process.alive?/1),
        dialing?: false,
        dial_task: if(batches == 0, do: nil, else: state.dial_task)
    }
  end

  @impl GenServer
  def terminate(_reason, state) do
    for pid <- [state[:dial_task] | Map.get(state, :dial_tasks, [])],
        is_pid(pid),
        Process.alive?(pid) do
      Process.exit(pid, :shutdown)
    end

    :ok
  end

  defp handle_tick(state, hash, connected) do
    cond do
      connected >= @swarm_cap and low_download_speed?(hash) and downloading?(hash) ->
        handle_tick_swarm_cap_evict(state, hash, connected)

      connected >= @swarm_cap ->
        {:noreply, state}

      low_download_speed?(hash) and downloading?(hash) and connected >= @low_connected_threshold ->
        handle_tick_snub(state, hash, connected)

      true ->
        handle_tick_replenish_dial(state, hash, connected)
    end
  end

  defp handle_tick_swarm_cap_evict(state, hash, connected) do
    {evicted, reason} = evict_stale_peers(hash, connected)

    if evicted > 0 do
      Logger.debug(
        "[peer_evict] hash=#{Torrent.hex_encoded_hash(hash)} n=#{evicted} reason=#{reason}"
      )
    end

    connected = Swarm.count(hash)
    handle_tick_replenish_dial(state, hash, connected)
  end

  defp handle_tick_snub(state, hash, connected) do
    now = System.monotonic_time(:millisecond)

    state =
      if is_nil(state.last_snub_ms) or now - state.last_snub_ms >= @snub_min_interval_ms do
        apply_snub_evict(state, hash, connected, now)
      else
        state
      end

    connected = Swarm.count(hash)
    handle_tick_replenish_dial(state, hash, connected)
  end

  defp apply_snub_evict(state, hash, connected, now) do
    evicted = evict_snub_peers(hash, connected)

    if evicted > 0 do
      Logger.debug("[peer_snub] hash=#{Torrent.hex_encoded_hash(hash)} n=#{evicted}")
      %{state | last_snub_ms: now}
    else
      state
    end
  end

  defp handle_tick_replenish_dial(state, _hash, connected) do
    maybe_replenish_discovery(state, connected)
    maybe_dial_or_noreply(state, connected)
  end

  defp maybe_continue_dial(state, queue, continue?) do
    if continue? do
      {:noreply, %{state | queue: queue}, {:continue, :dial}}
    else
      {:noreply, %{state | queue: queue}}
    end
  end

  defp maybe_dial(%{dialing?: true} = state, _connected), do: {:noreply, state}
  defp maybe_dial(state, connected) when connected >= @swarm_cap, do: {:noreply, state}

  defp maybe_dial(%{hash: hash} = state, connected) do
    {max_in_flight, max_batches} = dial_limits(hash)
    headroom = max_in_flight - MapSet.size(state.in_flight)

    if headroom <= 0 or state.batches >= max_batches do
      {:noreply, state}
    else
      dial_batch(state, min(batch_size(hash, connected), headroom))
    end
  end

  @spec dial_limits(Torrent.hash()) :: {pos_integer(), pos_integer()}
  defp dial_limits(hash) do
    if seeding?(hash),
      do: {@seed_batch, @seed_max_dial_batches},
      else: {@max_in_flight_dials, @max_dial_batches}
  end

  defp maybe_dial_or_noreply(state, connected) do
    if map_size(state.queue) > 0 do
      maybe_dial(state, connected)
    else
      {:noreply, state}
    end
  end

  defp dial_batch(%{hash: hash, queue: queue} = state, batch) do
    case select_dial_peers(state, hash, batch) do
      [] ->
        if map_size(queue) == 0 do
          PeerDiscovery.Announce.replenish_candidates(hash)
        end

        {:noreply, state}

      peers ->
        {:noreply, launch_dial_batch(state, hash, peers)}
    end
  end

  defp select_dial_peers(%{queue: queue, in_flight: in_flight}, hash, batch) do
    seeding? = seeding?(hash)

    hash
    |> prioritize_dial_queue(DialQueue.peers(queue))
    # An endpoint stays in the queue until its dial resolves, so overlapping
    # batches would otherwise pick the same one twice.
    |> Enum.reject(
      &(MapSet.member?(in_flight, {&1.ip, &1.port}) or
          (seeding? and skip_when_seeding?(hash, &1)))
    )
    |> Handshakes.select_peers_to_dial(hash, batch)
  end

  # `Handshakes.select_peers_to_dial/3` fills a small swarm's batch with endpoints
  # that are still in backoff, because a starved download has to try everything.
  # A seed must not: another seed drops us right after the handshake, tracker peers
  # carry no seed flag, and the same few would be redialled on every tick.
  @spec skip_when_seeding?(Torrent.hash(), Peer.t()) :: boolean()
  defp skip_when_seeding?(_hash, %Peer{seed: true}), do: true

  defp skip_when_seeding?(hash, %Peer{ip: ip, port: port}),
    do: Peer.DialBackoff.blocked?(hash, ip, port)

  defp launch_dial_batch(state, hash, peers) do
    selected_keys = Enum.map(peers, fn p -> {p.ip, p.port} end)
    parent = self()

    {:ok, dial_task} =
      Task.start(fn ->
        results = Handshakes.dial_peers(peers, hash)
        send(parent, {:dial_done, selected_keys, results})
      end)

    in_flight = MapSet.union(state.in_flight, MapSet.new(selected_keys))
    batches = state.batches + 1
    {max_in_flight, max_batches} = dial_limits(hash)

    %{
      state
      | in_flight: in_flight,
        batches: batches,
        dial_tasks: [dial_task | state.dial_tasks],
        dialing?: MapSet.size(in_flight) >= max_in_flight or batches >= max_batches,
        dial_task: dial_task
    }
  end

  defp record_failures(hash, {ok_count, failures, failed_peers}, connected) do
    Enum.each(failed_peers, fn {peer, reason} ->
      Peer.DialBackoff.record(hash, peer.ip, peer.port, reason)

      # Handoff failure means the endpoint completed the BT handshake — NAT punch
      # would target an already reachable host; genuine connect/handshake fails still punch.
      unless reason == :socket_handoff_failed do
        Peer.Holepunch.maybe_request(hash, peer, reason)
      end
    end)

    if ok_count > 0 or map_size(failures) > 0 do
      Logger.debug(
        "[peer_dial] manager hash=#{Torrent.hex_encoded_hash(hash)} ok=#{ok_count} failed=#{inspect(failures)} connected=#{connected}"
      )
    end
  end

  defp batch_size(hash, connected) do
    cond do
      seeding?(hash) -> @seed_batch
      escalate?(hash, connected) -> @escalated_batch
      true -> @default_batch
    end
  end

  defp tick_interval(hash, connected) do
    if escalate?(hash, connected), do: @escalated_interval_ms, else: @normal_interval_ms
  end

  defp escalate?(hash, connected) do
    cond do
      connected >= @target_connected -> false
      seeding?(hash) -> false
      connected < @low_connected_threshold -> true
      low_download_speed?(hash) and connected < div(@target_connected, 2) -> true
      # Under CGNAT, connected count ≠ useful unchoked seeders: many peers can be
      # choke-cycling without delivering bytes. When throughput is dead but we still
      # have headroom below @target_connected, keep requesting fresh candidates even
      # above the soft div(target,2)=25 band (e.g. 31 connected at ~0 B/s).
      low_download_speed?(hash) and connected < @target_connected -> true
      true -> false
    end
  end

  # Push discovery to hand us fresh candidates. Two mechanisms:
  #   * `request_peer_refresh` triggers a fresh tracker/DHT hit inside Announce,
  #     naturally rate-limited to ~30s per @under_target_announce_sec — safe to
  #     call unconditionally under target.
  #   * `replenish_candidates` re-emits Announce's already-cached peer list back
  #     to us via `offer_peers` (cheap `Map.put` per peer into our queue) — good
  #     for the case where we've already dialed everything we know about.
  #
  # Under escalation we do BOTH on every tick / dial_done — the old code only
  # requested a refresh when our queue was empty, and only replenished from cache
  # when the queue fell below @default_batch. That left a torrent stuck below
  # target dialling the same ~40 candidates repeatedly instead of asking for
  # more. Baseline (non-escalate) behaviour is preserved: idle-queue → refresh,
  # low queue → replenish.
  defp maybe_replenish_discovery(%{hash: hash, queue: queue}, connected) do
    cond do
      connected >= @target_connected ->
        :ok

      # Announce hands fresh tracker and DHT peers to the dialer only while the
      # torrent downloads. A torrent that is complete when it starts never had a
      # queue, so without asking for the cached peers it would never dial.
      escalate?(hash, connected) or (map_size(queue) == 0 and seeding?(hash)) ->
        PeerDiscovery.Announce.request_peer_refresh(hash)
        PeerDiscovery.Announce.replenish_candidates(hash)
        :ok

      map_size(queue) == 0 ->
        PeerDiscovery.Announce.request_peer_refresh(hash)
        :ok

      map_size(queue) < @default_batch ->
        PeerDiscovery.Announce.replenish_candidates(hash)
        :ok

      true ->
        :ok
    end
  end

  # `Torrent.Model` reports the download rate in bytes per millisecond, usually as
  # a float. The guard used to accept only integers, so the real (float) readout
  # never matched and every downloading torrent counted as "low speed" whatever it
  # was doing: escalated discovery below 50 peers and the snub path at 12+ stayed
  # on for torrents running at MB/s.
  defp low_download_speed?(hash) do
    case Torrent.get(hash, :speed) do
      %{download: per_ms} when is_number(per_ms) -> per_ms * 1_000 < @low_speed_bytes_per_sec
      _ -> true
    end
  catch
    :exit, _ -> true
  end

  @spec seeding?(Torrent.hash()) :: boolean()
  defp seeding?(hash) do
    case Torrent.get(hash, [:peer_status, :left]) do
      [:seed, _] -> true
      [_, 0] -> true
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  # Never evict download-usefulness peers on completed torrents — seeding slots
  # are upload relationships, not leech throughput.
  defp downloading?(hash) do
    case Torrent.get(hash, [:peer_status, :left]) do
      [status, left] when status != :seed and is_integer(left) and left > 0 -> true
      _ -> false
    end
  catch
    _ -> false
  end

  # Below swarm cap but above the micro-swarm floor: drop a few peers that have
  # delivered zero bytes for @snub_grace_ms wall-clock time to free dial slots
  # without waiting for the hard @swarm_cap freeze (common at 30–50 connected
  # under CGNAT). Do not require choke_me?: optimistic unchoke cycles every 1–3s
  # reset choke_me before grace expires; zero-byte age is the real snub signal.
  defp evict_snub_peers(hash, connected) do
    candidates =
      hash
      |> Swarm.peer_supervisors()
      |> Enum.flat_map(&peer_eviction_candidate/1)

    pids = select_snub_eviction_pids(candidates, connected)

    if pids == [] do
      0
    else
      :ok = Swarm.evict_peers(hash, pids)
      length(pids)
    end
  end

  defp select_snub_eviction_pids(candidates, connected) do
    productive = productive_source_count(candidates)

    candidates
    |> Enum.filter(&snub_eligible?(&1, productive))
    |> Enum.sort_by(fn {_pid, info} -> eviction_sort_key(info) end)
    |> take_snub_batch(connected)
  end

  # At most @snub_evict_batch, and never below the micro-swarm floor.
  defp take_snub_batch(sorted_candidates, connected) do
    sorted_candidates
    |> Enum.reduce({[], connected}, fn {pid, _info}, {acc, remaining} ->
      if length(acc) < @snub_evict_batch and remaining - 1 >= @low_connected_threshold do
        {[pid | acc], remaining - 1}
      else
        {acc, remaining}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp snub_eligible?({_pid, info}, productive) do
    not snub_exempt?(info, productive) and (zero_byte_snub?(info) or idle_unchoked_snub?(info))
  end

  # Seeders with overlapping usefulness (bitfield :all) may show zero downloaded_bytes
  # until the first unchoke/block — snubbing them frees dial slots we need them for.
  #
  # The exemption is lifted for a seeder that (1) holds requests we sent it
  # (`in_flight > 0`: it was asked and stayed silent — a seed we never gave work to
  # is our scheduling's fault, not its) and (2) has at least
  # @plentiful_productive_sources other peers delivering. `productive` counts only
  # peers that are NOT themselves snub candidates, so evicting the stalled ones can
  # never talk the manager into evicting the last working source.
  defp snub_exempt?(%{useful?: true, seeder?: true} = info, productive) do
    not (Map.get(info, :in_flight, 0) > 0 and productive >= @plentiful_productive_sources)
  end

  defp snub_exempt?(_info, _productive), do: false

  # Peers that are unchoked, have delivered bytes, and did so within the idle
  # window: the ones actually carrying the download.
  defp productive_source_count(candidates) do
    Enum.count(candidates, fn {_pid, info} ->
      not info.choke_me? and info.downloaded_bytes > 0 and info.idle_ms < @idle_unchoked_snub_ms
    end)
  end

  # Wall-clock zero-byte snub: connected long enough but never delivered.
  defp zero_byte_snub?(info) do
    info.downloaded_bytes == 0 and info.age_ms >= @snub_grace_ms
  end

  # Idle-while-unchoked: peer unchoked us but sent no blocks recently. Catches
  # optimistic-unchoke cycles that reset choke_me before @snub_grace_ms expires.
  defp idle_unchoked_snub?(info) do
    not info.choke_me? and
      info.idle_ms >= @idle_unchoked_snub_ms and
      info.age_ms >= @idle_unchoked_snub_ms
  end

  # At swarm cap with dead throughput, disconnect choke-cycling / zero-overlap
  # peers so ConnectionManager can dial fresh seeders (critical under CGNAT where
  # cap freeze previously blocked all discovery).
  defp evict_stale_peers(hash, connected) do
    candidates =
      hash
      |> Swarm.peer_supervisors()
      |> Enum.flat_map(&peer_eviction_candidate/1)

    pids = select_eviction_pids(candidates, connected)

    if pids == [] do
      {0, nil}
    else
      reason = eviction_log_reason(candidates, pids)
      :ok = Swarm.evict_peers(hash, pids)
      {length(pids), reason}
    end
  end

  defp peer_eviction_candidate(pid) do
    with key when is_tuple(key) <- Peer.get_key(pid),
         info when is_map(info) <- Peer.Controller.eviction_info(key) do
      [{pid, info}]
    else
      _ -> []
    end
  end

  defp select_eviction_pids(candidates, connected) do
    candidates
    |> eligible_eviction_candidates()
    |> pick_eviction_pids(connected)
  end

  @spec eligible_eviction_candidates(list()) :: list()
  defp eligible_eviction_candidates(candidates) do
    candidates
    |> Enum.filter(&eviction_eligible?/1)
    |> Enum.sort_by(fn {_pid, info} -> eviction_sort_key(info) end)
  end

  @spec pick_eviction_pids(list(), non_neg_integer()) :: [pid()]
  defp pick_eviction_pids(sorted_candidates, connected) do
    sorted_candidates
    |> Enum.reduce({[], connected}, fn {pid, info}, {acc, remaining} ->
      if length(acc) < @evict_batch and may_evict?(info, remaining) do
        {[pid | acc], remaining - 1}
      else
        {acc, remaining}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp eviction_eligible?({_pid, info}) do
    (info.downloaded_bytes == 0 and info.age_ms >= @zero_upload_grace_ms) or
      (info.useful? == false and info.age_ms >= @useless_grace_ms)
  end

  # Prefer choked peers (not delivering) and oldest connections first.
  defp eviction_sort_key(info) do
    choke_rank = if info.choke_me?, do: 0, else: 1
    {choke_rank, -info.age_ms}
  end

  # Keep at least @low_connected_threshold peers unless they are provably useless
  # (no overlapping missing pieces) — useless evictions may drop below the floor.
  defp may_evict?(info, remaining_connected) do
    info.useful? == false or remaining_connected - 1 >= @low_connected_threshold
  end

  defp eviction_log_reason(candidates, evicted_pids) do
    evicted = MapSet.new(evicted_pids)

    candidates
    |> Enum.filter(fn {pid, _} -> MapSet.member?(evicted, pid) end)
    |> Enum.map(fn {_pid, info} -> eviction_reason_label(info) end)
    |> Enum.frequencies()
    |> Enum.map_join(",", fn {reason, count} -> "#{reason}:#{count}" end)
  end

  defp eviction_reason_label(%{downloaded_bytes: 0, useful?: false}), do: "useless"

  defp eviction_reason_label(%{downloaded_bytes: 0}), do: "zero_upload"

  defp eviction_reason_label(_), do: "useless"

  @spec offer_opts(map()) :: keyword()
  defp offer_opts(%{hash: hash}) do
    [hash: hash, clients: dial_client_refs(hash)]
  end

  @spec dial_client_refs(Torrent.hash()) :: map()
  defp dial_client_refs(_hash) do
    ips = Acceptor.primary_ips()
    port = Application.get_env(:elixir_torrent, :listen_port, 6881)

    %{
      inet: if(is_tuple(ips.inet), do: {ips.inet, port}),
      inet6: if(is_tuple(ips.inet6), do: {ips.inet6, port})
    }
  end
end
