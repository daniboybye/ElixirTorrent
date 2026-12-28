defmodule Torrent.Controller do
  @moduledoc """
  Download pump GenServer: rarest-first piece scheduling and endgame orchestration.
  """

  use GenServer
  use Via

  import Process, only: [send_after: 3]

  alias Peer.Controller.State
  alias Torrent.{Downloads, Model, PiecesStatistic, Superseed, Swarm}

  require Logger

  @next_piece_timeout 2_500
  # Concurrent in-flight pieces per torrent. Each active piece is what lets a
  # peer be busy: with only 3, a 100-seeder swarm had all but ~3 connections
  # idle. ~1 MiB piece buffers × 12 is a modest memory cost for keeping the
  # whole swarm working (libtorrent keeps dozens in flight).
  @max_parallel_pieces 12

  @doc false
  @spec effective_max_parallel(non_neg_integer()) :: pos_integer()
  def effective_max_parallel(unchoked_count)
      when is_integer(unchoked_count) and unchoked_count >= 0 do
    # Download throughput is bounded by peers that have unchoked us (each can
    # pipeline many in-flight requests). Extra piece workers only mark rare
    # pieces :processing without progressing when unchokes are scarce (typical
    # under CGNAT). Scale with unchoked slots, still cap at the nominal max.
    min(@max_parallel_pieces, max(unchoked_count * 2, 1))
  end

  # Belt-and-braces pump reconciliation. The download pump is edge-triggered by
  # block arrivals + piece completions + peer-handoff kicks; a live audit found
  # cases where all edges were missed (workers dying abnormally, peers pinned to
  # drained pieces, casts to dead workers silently swallowed) and the pump would
  # stall while peers stayed live and interested. This periodic tick is the
  # level-triggered safety net: every ~2s, if we're under-filled and have peers,
  # nudge {:next_piece, :rare}. It's cheap (single active_indices/1 call +
  # Swarm.count/1) and idempotent (the {:next_piece} handler checks capacity).
  @reconcile_interval 2_000
  # Nominal target for the fill loop after starting a piece — small delay lets
  # this piece's requests_are_dealt closure interleave with the next pick, so
  # we bring the active-pieces set up to @max_parallel_pieces without hammering.
  @post_start_pump_delay 250
  # Rate-limit "download waiting" — reconcile_pump + peer kicks can fire
  # {:next_piece} many times per second while conn=0; one line/min is enough.
  @download_waiting_log_interval_sec 60
  # A {:next_piece} that cannot place a piece reschedules itself, and every
  # independent trigger — the 2 s reconcile tick, peer handoff kicks, each
  # piece's requests_are_dealt closure — starts another such chain. Nothing
  # deduplicated them, so the chains simply accumulated: a live debug build went
  # from 99 to ~2600 discovery dial cycles per minute over twelve minutes with no
  # change in swarm size, and the tracker started answering 403. One pending wake
  # per controller is enough, because every wake runs the same full pump attempt.
  @next_piece_timer_key :next_piece_timer

  @spec start_link(Torrent.hash()) :: GenServer.on_start()
  def start_link(hash),
    do: GenServer.start_link(__MODULE__, hash, name: via(hash))

  @doc """
  Nudge the download scheduler immediately (e.g. after a peer handoff or have_all).
  """
  @spec kick(Torrent.hash()) :: :ok
  def kick(hash) do
    case GenServer.whereis(via(hash)) do
      nil ->
        :ok

      pid ->
        send(pid, {:next_piece, :random})
        :ok
    end
  end

  @doc false
  @spec resume_ready(Torrent.hash()) :: :ok
  def resume_ready(hash) do
    case GenServer.whereis(via(hash)) do
      nil -> :ok
      pid -> send(pid, :resume_ready)
    end

    :ok
  end

  @spec init(Torrent.hash()) :: {:ok, Torrent.hash()}
  def init(hash) do
    :ok = PeerDiscovery.ensure_announce(hash)
    {:ok, hash}
  end

  @spec handle_info(term(), Torrent.hash()) :: {:noreply, Torrent.hash()}
  def handle_info(:resume_ready, hash) do
    Logger.info(
      "[resume] controller_start hash=#{Torrent.hex_encoded_hash(hash)} scheduling download"
    )

    schedule_next_piece(:random, 500)
    send_after(self(), :unchoke, 1_000)
    # Kick off the periodic pump reconciler — see @reconcile_interval.
    send_after(self(), :reconcile_pump, @reconcile_interval)
    {:noreply, hash}
  end

  # Level-triggered safety net for the download request pump. Runs every
  # @reconcile_interval regardless of edges. If we're below @max_parallel_pieces
  # active pieces AND we have connected peers, post {:next_piece, :rare} —
  # the {:next_piece} handler will pick up the actual work (or no-op if the
  # world already recovered). Always reschedules itself; the timer is cheap.
  def handle_info(:reconcile_pump, hash) do
    active = Downloads.active_indices(hash)
    active_count = length(active)
    connected = Swarm.count(hash)
    unchoked = Swarm.unchoked_for_us_count(hash)
    effective_max = effective_max_parallel(unchoked)

    {active, active_count} =
      if orphan_reconcile?(connected, unchoked, active_count) do
        reconcile_idle_orphan_pieces(hash, active)
        active = Downloads.active_indices(hash)
        {active, length(active)}
      else
        {active, active_count}
      end

    reconcile_pump_kick(hash, active_count, effective_max, connected, unchoked)
    reconcile_endgame_mode(hash, active)
    reconcile_refresh_interest(hash, active, active_count, connected)

    send_after(self(), :reconcile_pump, @reconcile_interval)
    {:noreply, hash}
  end

  def handle_info({:next_piece, strategy}, hash) do
    cancel_next_piece_timer()
    strategy = collapse_queued_next_piece(strategy)

    cond do
      # Trackers can hold a stopping torrent for 15 seconds, and peers still connect
      # and kick the pump. Its piece workers are gone, so there is nothing to start.
      stopping?(hash) ->
        :ok

      Model.downloaded?(hash) ->
        mark_complete(hash)

      Swarm.count(hash) > 0 ->
        next_piece(hash, strategy)

      true ->
        [downloaded, left, status] = Model.get(hash, [:downloaded, :left, :peer_status])
        connected = Swarm.count(hash)

        maybe_log_download_waiting(hash, connected, downloaded, left, status)

        Model.set_peer_status(hash, :connecting_to_peers)
        PeerDiscovery.connecting_to_peers(hash)
        schedule_next_piece(strategy, 20_000)
    end

    {:noreply, hash}
  end

  def handle_info(:unchoke, hash) do
    send_after(self(), :reset_rank, 10_000)
    Swarm.unchoke(hash)

    {:noreply, hash}
  end

  def handle_info(:reset_rank, hash) do
    send_after(self(), :unchoke, 10_000)
    Swarm.reset_rank(hash)

    {:noreply, hash}
  end

  defp next_piece(hash, strategy) do
    active = Downloads.active_indices(hash)
    connected = Swarm.count(hash)
    unchoked = Swarm.unchoked_for_us_count(hash)
    effective_max = effective_max_parallel(unchoked)

    cond do
      length(active) < effective_max ->
        pick_and_start_piece(hash, strategy, active, connected)

      length(active) < @max_parallel_pieces ->
        start_piece_for_idle_peer(hash, strategy, active)

      true ->
        schedule_next_piece(strategy, 500)
    end
  end

  # The cap counts pieces, not who can work on them. When the active ones are
  # pieces an unchoking peer does not have (they wait on peers that choke us),
  # that peer would have nothing to request: start one it does have.
  defp start_piece_for_idle_peer(hash, strategy, active) do
    with [_ | _] = bitfields <- Swarm.idle_unchoked_bitfields(hash, active),
         only = fn index -> Enum.any?(bitfields, &State.bitfield_has?(&1, index)) end,
         index when is_integer(index) <-
           PiecesStatistic.choice_piece(hash, strategy, exclude: active, only: only) do
      start_piece_download(hash, index, strategy)
    else
      _ -> schedule_next_piece(strategy, 500)
    end
  end

  defp pick_and_start_piece(hash, strategy, active, connected) do
    opts = [exclude: active]
    index = choice_piece_with_reconcile(hash, strategy, opts, active)

    case index do
      nil ->
        handle_no_piece_choice(hash, strategy, active, connected)

      index ->
        handle_piece_choice(hash, strategy, index, active, connected)
    end
  end

  defp choice_piece_with_reconcile(hash, strategy, opts, active) do
    case PiecesStatistic.choice_piece(hash, strategy, opts) do
      nil ->
        cleared =
          PiecesStatistic.reconcile_stale_statuses(hash, &Downloads.piece_active?(hash, &1))

        if cleared > 0 do
          Logger.debug(
            "[piece_picker] hash=#{Torrent.hex_encoded_hash(hash)} reconcile_stale cleared=#{cleared} active=#{length(active)}"
          )
        end

        PiecesStatistic.choice_piece(hash, strategy, opts)

      index ->
        index
    end
  end

  defp handle_no_piece_choice(hash, strategy, active, connected) do
    Logger.debug(
      "[piece_picker] hash=#{Torrent.hex_encoded_hash(hash)} strategy=#{strategy} chosen=none connected=#{connected} reason=no_available_pieces active_pieces=#{length(active)}"
    )

    if Model.downloaded?(hash) do
      mark_complete(hash)
    else
      fallback_when_no_piece(hash, active, connected)
      schedule_next_piece(strategy, @next_piece_timeout)
    end
  end

  defp fallback_when_no_piece(hash, active, connected) do
    if active != [] do
      index = hd(active)
      Model.set_peer_status(hash, index)
      Swarm.interested_for_piece(hash, index)
    else
      if connected > 0, do: PeerDiscovery.connecting_to_peers(hash)
      Model.set_peer_status(hash, nil)
    end
  end

  defp handle_piece_choice(hash, strategy, index, active, connected) do
    if Swarm.any_has_piece?(hash, index) or seeder_has_piece?(hash, index) do
      Logger.debug(
        "[piece_picker] hash=#{Torrent.hex_encoded_hash(hash)} strategy=#{strategy} chosen=#{index} connected=#{connected} peers_have=true active_pieces=#{length(active) + 1}"
      )

      start_piece_download(hash, index, strategy)
    else
      log_availability_mismatch(hash, index, connected)

      # The statistic claimed a peer has this piece but no connected peer
      # does — the count is stale (e.g. leaked on an unclean disconnect).
      # Reset it so the picker moves on; live HAVE/bitfield traffic will
      # re-establish the real availability.
      PiecesStatistic.reset_availability(hash, index)

      Model.set_peer_status(hash, nil)
      PeerDiscovery.connecting_to_peers(hash)
      schedule_next_piece(strategy, @next_piece_timeout)
    end
  end

  defp reconcile_pump_kick(hash, active_count, effective_max, connected, unchoked) do
    cond do
      Model.downloaded?(hash) ->
        :noop

      (active_count < effective_max or (unchoked > 0 and active_count < @max_parallel_pieces)) and
          connected > 0 ->
        Logger.debug(
          "[reconcile_pump] hash=#{Torrent.hex_encoded_hash(hash)} active=#{active_count} max=#{effective_max} unchoked=#{unchoked} peers=#{connected} kick=next_piece"
        )

        schedule_next_piece(:rare, 0)

      true ->
        Logger.debug(
          "[reconcile_pump] hash=#{Torrent.hex_encoded_hash(hash)} active=#{active_count} max=#{effective_max} unchoked=#{unchoked} peers=#{connected} action=none"
        )
    end
  end

  # Crossing into endgame is a property of the torrent, but the decision that
  # matters — may two peers hold the same block? — lives in each piece worker,
  # which read the mode when it started. Pieces already in flight at the
  # transition therefore stayed in normal mode and kept one-block-one-peer
  # exclusivity for the rest of the download, which is what left a torrent at
  # 99.94% with its last piece fully claimed by a single timing-out peer.
  defp reconcile_endgame_mode(hash, active) do
    if Model.get(hash, :mode) == :endgame do
      Enum.each(active, &Downloads.piece_enter_endgame(hash, &1))
    end
  end

  defp reconcile_refresh_interest(hash, active, active_count, connected) do
    # Endgame (or multiple in-flight pieces): refresh interest on every active
    # index, not only Model.peer_status. A single controller status made
    # Swarm.interested_for_piece a monopoly on one piece while choked peers
    # sat pinned there with zero bytes and starved the rest (BEP-3 endgame
    # needs redundant sources on ALL remaining pieces).
    if active_count > 0 and connected > 0 and
         (Model.get(hash, :mode) == :endgame or active_count > 1) do
      Enum.each(Enum.sort(active), &Swarm.interested_for_piece(hash, &1))
    end
  end

  defp start_piece_download(hash, index, strategy) do
    do_start_piece_download(hash, index, strategy)
  catch
    # The torrent began to stop after `stopping?/1` was checked. A missing
    # supervisor in a running torrent is a fault and still crashes.
    :exit, reason ->
      if stopping?(hash), do: :ok, else: exit(reason)
  end

  defp stopping?(hash), do: Model.get(hash, :event) == Torrent.stopped()

  defp do_start_piece_download(hash, index, strategy) do
    pid = self()

    Downloads.piece(
      hash,
      index,
      fn -> piece_completed(hash, index) end,
      fn -> send(pid, {:next_piece, :rare}) end
    )

    Model.set_peer_status(hash, index)
    Swarm.interested_for_piece(hash, index)

    # Immediately reschedule the pump so we drive active_indices up to the
    # effective parallel cap without waiting for this piece's requests_are_dealt
    # closure to fire (that closure only wakes on the last subpiece being handed
    # out, which never happens if the peer stalls). A small delay lets the just-
    # started piece begin taking requests before we contend again.
    schedule_next_piece(strategy, @post_start_pump_delay)
  end

  defp seeder_has_piece?(hash, index) do
    PiecesStatistic.availability(hash, index) > 0 and
      Enum.any?(Swarm.peer_supervisors(hash), &peer_offers_piece?(&1, index))
  end

  defp peer_offers_piece?(pid, index) do
    case Peer.get_key(pid) do
      key when is_tuple(key) -> safe_peer_has_piece?(key, index)
      _ -> false
    end
  end

  defp safe_peer_has_piece?(key, index) do
    Peer.Controller.has_all?(key) or Peer.Controller.has_index?(key, index)
  catch
    :exit, _ -> false
  end

  defp mark_complete(hash) do
    Model.set_peer_status(hash, :seed)
    Superseed.activate(hash, Swarm.confirmed_seed_count(hash))
    Swarm.seed(hash)
    Downloads.stop(hash)
  end

  defp piece_completed(hash, index) do
    [count] = Torrent.get(hash, [:pieces_count])

    # This callback only runs for a piece completed from the live peer download
    # path, never for startup resume verification. Entering here prevents a
    # long-complete torrent from being mistaken for a new initial seed.
    if Enum.all?(0..(count - 1), &(PiecesStatistic.get_status(hash, &1) == :complete)) do
      Superseed.arm(hash)
    else
      Swarm.have(hash, index)
    end
  end

  defp log_availability_mismatch(hash, index, connected) do
    seeder_count =
      hash
      |> Swarm.peer_supervisors()
      |> Enum.count(fn pid ->
        case Peer.get_key(pid) do
          key when is_tuple(key) -> safe_peer_has_all?(key)
          _ -> false
        end
      end)

    Logger.warning(
      "[piece_picker] hash=#{Torrent.hex_encoded_hash(hash)} chosen=#{index} connected=#{connected} peers_have=false seeders=#{seeder_count} stat=#{PiecesStatistic.availability(hash, index)}"
    )
  end

  defp safe_peer_has_all?(key) do
    Peer.Controller.has_all?(key)
  catch
    :exit, _ -> false
  end

  # Level-triggered backstop when the swarm cannot deliver blocks (conn=0) or
  # nobody has unchoked us yet (unchoked=0). Idle piece workers — requests=[]
  # because peers dropped before request/3 — otherwise pin active=1 and freeze
  # the pump until the 100s stall timer (now 10s orphan probe, but reconcile
  # is the fast path on reconnect).
  defp orphan_reconcile?(connected, unchoked, active_count) do
    active_count > 0 and (connected == 0 or unchoked == 0)
  end

  defp reconcile_idle_orphan_pieces(hash, active) do
    active
    |> Enum.reject(&Downloads.piece_has_in_flight?(hash, &1))
    |> Enum.each(&Downloads.abort_idle_piece(hash, &1, force: true))
  end

  # An immediate kick stays a plain `send`: `send_after(_, 0)` hands delivery to
  # the timer service, which loses the ordering guarantee that a self-send is
  # already queued before the next message this process handles. Bursts of these
  # are collapsed on the receiving side instead.
  defp schedule_next_piece(strategy, 0) do
    send(self(), {:next_piece, strategy})
    :ok
  end

  defp schedule_next_piece(strategy, delay) do
    case Process.get(@next_piece_timer_key) do
      ref when is_reference(ref) ->
        if Process.read_timer(ref), do: :ok, else: put_next_piece_timer(strategy, delay)

      _ ->
        put_next_piece_timer(strategy, delay)
    end
  end

  defp put_next_piece_timer(strategy, delay) do
    Process.put(@next_piece_timer_key, send_after(self(), {:next_piece, strategy}, delay))
    :ok
  end

  # We are about to run the pump, so any wake still armed for it is redundant.
  # Dropping only the stored reference would leave that timer to fire later and
  # start a second chain — which is precisely how the chains accumulated.
  defp cancel_next_piece_timer do
    case Process.delete(@next_piece_timer_key) do
      ref when is_reference(ref) -> Process.cancel_timer(ref)
      _ -> :ok
    end

    :ok
  end

  # Immediate `send`s (Controller.kick/1, the reconcile kick) bypass the timer,
  # so a burst can still be sitting in the mailbox. Handling one is equivalent to
  # handling all of them; `:rare` wins over `:random` because rarest-first is the
  # strategy the reconcile path asks for.
  defp collapse_queued_next_piece(strategy) do
    receive do
      {:next_piece, queued} -> collapse_queued_next_piece(merge_strategy(strategy, queued))
    after
      0 -> strategy
    end
  end

  defp merge_strategy(:rare, _), do: :rare
  defp merge_strategy(_, queued), do: queued

  defp maybe_log_download_waiting(hash, connected, downloaded, left, status) do
    key = {:download_waiting_logged, hash}
    now = System.monotonic_time(:second)
    last = Process.get(key, 0)

    if now - last >= @download_waiting_log_interval_sec do
      Logger.debug(
        "download waiting hash=#{Torrent.hex_encoded_hash(hash)} connected=#{connected} downloaded=#{downloaded} left=#{left} status=#{inspect(status)}"
      )

      Process.put(key, now)
    end
  end
end
