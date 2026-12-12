defmodule Torrent.Swarm do
  @moduledoc """
  Peer assignment and connection lifecycle for one torrent (dial, pin pieces, disconnect).
  """

  use Via

  alias __MODULE__.Disconnect
  alias Torrent.{Downloads, Model}

  require Logger

  @spec child_spec(Torrent.hash()) :: Supervisor.child_spec()
  def child_spec(hash) do
    %{
      id: __MODULE__,
      type: :supervisor,
      start: {
        DynamicSupervisor,
        :start_link,
        [
          [
            name: via(hash),
            extra_arguments: [hash],
            strategy: :one_for_one,
            max_restarts: 0
          ]
        ]
      }
    }
  end

  @spec interested(Torrent.hash(), Torrent.index()) :: :ok
  def interested(hash, index), do: interested_for_piece(hash, index)

  @spec interested_for_piece(Torrent.hash(), Torrent.index()) :: :ok
  def interested_for_piece(hash, index) do
    hash
    |> interest_peer_pids(index)
    |> Enum.each(fn pid ->
      case Peer.get_key(pid) do
        key when is_tuple(key) -> Peer.Controller.interested_sync(key, index)
        _ -> :ok
      end
    end)
  end

  @doc false
  @spec assign_peer_to_piece?(Torrent.hash(), Peer.key(), Torrent.index(), [Torrent.index()]) ::
          boolean()
  def assign_peer_to_piece?(hash, key, index, active_indices) when is_list(active_indices) do
    do_assign_peer_to_piece?(hash, key, index, active_indices)
  end

  @spec assign_peer_to_piece?(Torrent.hash(), Peer.key(), Torrent.index()) :: boolean()
  def assign_peer_to_piece?(hash, key, index) do
    do_assign_peer_to_piece?(hash, key, index, Downloads.active_indices(hash))
  end

  @doc false
  @spec interest_peer_pids(Torrent.hash(), Torrent.index()) :: [pid()]
  def interest_peer_pids(hash, index) do
    active = Downloads.active_indices(hash)

    hash
    |> peer_pids()
    |> sort_peers_seeders_first()
    |> Enum.flat_map(&interest_pid_if_assignable(hash, index, active, &1))
  end

  @doc false
  @spec sort_peers_seeders_first([pid()]) :: [pid()]
  def sort_peers_seeders_first(pids) do
    # Seeders (bitfield :all) have every piece and usually higher upload; under
    # scarce unchokes, pin them first so their request pipeline fills before
    # fellow leechers race for the same blocks.
    Enum.sort_by(pids, &peer_seeder_rank/1)
  end

  # Decide whether to (re)pin a peer to the new `index`. Peer must have the
  # bitfield bit set. Then:
  #   * no current pin → assign
  #   * already pinned to this index → keep
  #   * pinned to another piece that is no longer active → free to move
  #   * pinned to another piece that IS still active BUT has no unclaimed
  #     subpieces left (drained) → free to move. This is the fix: without
  #     it, a peer would sit pinned to a drained piece until its worker
  #     died, losing all its bandwidth to the pump.
  #   * pinned to another active piece that still has something for it BUT this
  #     peer is choked and has delivered zero bytes on the pin for longer than
  #     @stale_pin_ms → free to move (endgame monopoly fix). In endgame, a
  #     stable hash spreads useless pins across ALL remaining indices so one
  #     choked piece does not hoard the whole swarm.
  #   * otherwise: keep the current pin (they're presumably still working).
  defp do_assign_peer_to_piece?(hash, key, index, active_indices) do
    Peer.Controller.has_index?(key, index) and
      case Peer.Controller.download_piece(key) do
        nil ->
          true

        ^index ->
          true

        other ->
          endgame? = Model.get(hash, :mode) == :endgame

          target_accepts_repin?(hash, index, endgame?) and
            may_leave_pin?(hash, key, index, other, active_indices)
      end
  catch
    :exit, _ -> false
  end

  # Only gates *moving* a peer, never its first pin: `interested` is sent from
  # `check_interested/1`, which needs an integer pin, so refusing a peer that has
  # none would leave it permanently un-interested and therefore never unchoked.
  #
  # Moving one is different. Pinning a peer to a piece whose blocks are all
  # already claimed parks its bandwidth until something else moves it. Live: 27
  # of 37 peers pinned to 4 such pieces while 8 active pieces with 49-64 free
  # blocks had no peer at all. A piece with no worker yet is accepted; it is
  # about to start.
  defp target_accepts_repin?(hash, index, endgame?) do
    case Downloads.piece_whereis(hash, index) do
      nil -> true
      _pid -> endgame? or Downloads.piece_has_unclaimed?(hash, index)
    end
  end

  defp may_leave_pin?(hash, key, index, other, active_indices) do
    cond do
      other not in active_indices ->
        true

      pin_drained?(hash, other, Peer.key_to_id(key)) ->
        endgame_target_allows?(hash, key, index, active_indices)

      useless_pin_may_switch?(hash, key, index, other, active_indices) ->
        true

      true ->
        false
    end
  end

  # Where a freed peer is allowed to land. Outside endgame nothing extra is
  # needed: `target_accepts_repin?/3` requires the target to still hold
  # unclaimed blocks, so a piece stops accepting peers once they have claimed
  # everything it has. Endgame accepts *any* active index by design, which
  # leaves the count unbounded — and `reconcile_refresh_interest/4` walks every
  # active index in order, so without a gate the whole freed set lands on
  # whichever index it reaches first. The stable hash spreads them across the
  # remaining indices instead, which is what endgame wants anyway: redundant
  # sources on all of them rather than a crowd on one.
  defp endgame_target_allows?(hash, key, index, active_indices) do
    case Model.get(hash, :mode) do
      :endgame when length(active_indices) > 1 ->
        endgame_preferred_index(key, active_indices) == index

      _ ->
        true
    end
  end

  # "Nothing here for this peer any more." Outside endgame that means every
  # block has been claimed *by someone else*, so this peer cannot be handed one
  # and holding it here only wastes it. Endgame deliberately re-requests
  # in-flight blocks from several peers, so there the pin stays useful until the
  # piece is genuinely finished.
  #
  # The peer's own in-flight requests have to count as work, or the rule eats
  # itself: a peer that has claimed every remaining block makes the piece look
  # drained, gets moved off, and the move cancels the very requests that drained
  # it — so the blocks return to `waiting`, the piece looks workable again, and
  # the next reconcile tick pins the peer straight back. Live, that oscillated at
  # the 2 s tick: one peer re-sent the same block 79 times in ten minutes and
  # delivered none of it, and the swarm as a whole sent 17 requests per block
  # received.
  #
  # The question is asked of the piece worker rather than split on the torrent's
  # mode, because the two do not agree: a torrent enters `:endgame` while the
  # workers it already started keep running in normal mode, and the endgame
  # branch used to probe `piece_has_waiting?/2`, which counts *other* peers'
  # in-flight blocks. On a normal-mode piece that is precisely the wrong answer —
  # it cannot hand this peer one of those blocks — so the pin was held forever.
  # Live on a torrent parked at 99.18%: 8 of 10 peers pinned to one piece with no
  # unclaimed blocks left, three of them unchoked and idle, while six pieces sat
  # with all 64 blocks unclaimed and no peer at all.
  #
  # `waiting` already encodes the mode, which is why one probe serves both: a
  # normal-mode worker drops a block from `waiting` when it hands it out, while
  # an endgame worker keeps it there until it is *delivered*, so redundant
  # re-requests stay possible and the pin stays useful until the piece is
  # genuinely finished — the endgame behaviour the split was there to protect.
  defp pin_drained?(hash, index, peer_id),
    do: not Downloads.piece_serves_peer?(hash, index, peer_id)

  # A peer choked with zero bytes on its current pin for long enough is not
  # contributing to that piece. In endgame, only re-pin to another active
  # index when a stable hash says this peer "owns" that index — otherwise
  # reconcile's multi-interest pass would leave every peer on the last index.
  defp useless_pin_may_switch?(hash, key, index, _other, active_indices) do
    Peer.Controller.stale_useless_pin?(key) and
      endgame_target_allows?(hash, key, index, active_indices)
  end

  # Spreads peers across the remaining indices by hashing the *peer*. The key is
  # `{id, hash}` (`Peer.make_key/2`), and this destructured it as `{_hash,
  # peer_id}` — so every peer on a torrent hashed the same value and got the same
  # answer, funnelling the whole swarm onto one index instead of spreading it.
  # That is the inverse of the intent, and it is what held 8 of 10 peers on a
  # single piece while a torrent sat at 99.18%.
  defp endgame_preferred_index(key, active_indices) do
    sorted = Enum.sort(active_indices)
    Enum.at(sorted, :erlang.phash2(Peer.key_to_id(key), length(sorted)))
  end

  @spec seed(Torrent.hash()) :: :ok
  def seed(hash), do: each_childred(hash, &Peer.seed/1)

  @spec have(Torrent.hash(), Torrent.index()) :: :ok
  def have(hash, index) do
    if Torrent.Superseed.active?(hash) do
      :ok
    else
      each_childred(hash, &Peer.have(&1, index))
    end
  end

  @doc false
  @spec confirmed_seed_count(Torrent.hash()) :: non_neg_integer()
  def confirmed_seed_count(hash) do
    hash
    |> peer_pids()
    |> Enum.count(fn pid ->
      case Peer.get_key(pid) do
        key when is_tuple(key) -> peer_seeder?(key)
        _ -> false
      end
    end)
  end

  @spec reset_rank(Torrent.hash()) :: :ok
  def reset_rank(hash), do: each_childred(hash, &Peer.reset_rank/1)

  @spec unchoke(Torrent.hash()) :: :ok
  def unchoke(hash) do
    if torrent_offers_pieces?(hash) do
      do_unchoke(hash)
    else
      Logger.debug(
        "[peer_upload] hash=#{Torrent.hex_encoded_hash(hash)} unchoke_skip reason=no_pieces_to_offer"
      )

      :ok
    end
  end

  @spec do_unchoke(Torrent.hash()) :: :ok
  defp do_unchoke(hash) do
    ranks = sorted_peer_ranks(hash)
    {unchoking, choking} = split_unchoke_slots(ranks)
    log_unchoke_cycle(hash, unchoking, choking, ranks)
    apply_choke_cycle(hash, unchoking, choking)
  end

  defp sorted_peer_ranks(hash) do
    hash
    |> peer_pids()
    |> Enum.flat_map(&safe_rank/1)
    |> Enum.sort_by(&elem(&1, 0), &(&2 > &1))
  end

  defp log_unchoke_cycle(hash, unchoking, choking, ranks) do
    if unchoking != [] or choking != [] do
      Logger.debug(
        "[peer_upload] hash=#{Torrent.hex_encoded_hash(hash)} unchoke_cycle unchoking=#{length(unchoking)} choking=#{length(choking)} interested=#{length(ranks)}"
      )
    end
  end

  defp apply_choke_cycle(hash, unchoking, choking) do
    Enum.each(unchoking, fn {_, id} -> safe_peer_op(fn -> Peer.unchoke(hash, id) end) end)
    Enum.each(choking, fn {_, id} -> safe_peer_op(fn -> Peer.choke(hash, id) end) end)
    :ok
  end

  @spec torrent_offers_pieces?(Torrent.hash()) :: boolean()
  defp torrent_offers_pieces?(hash) do
    if Torrent.Model.downloaded?(hash) do
      true
    else
      torrent_has_any_have_bit?(hash)
    end
  catch
    :exit, _ -> false
  end

  defp torrent_has_any_have_bit?(hash) do
    case Torrent.get(hash, [:pieces_count]) do
      [count] when is_integer(count) and count > 0 ->
        Enum.any?(0..(count - 1), &Torrent.have?(hash, &1))

      _ ->
        false
    end
  end

  defp interest_pid_if_assignable(hash, index, active, pid) do
    case Peer.get_key(pid) do
      key when is_tuple(key) ->
        if do_assign_peer_to_piece?(hash, key, index, active), do: [pid], else: []

      _ ->
        []
    end
  end

  @spec any_has_piece?(Torrent.hash(), Torrent.index()) :: boolean()
  def any_has_piece?(hash, index) do
    hash
    |> peer_pids()
    |> Enum.any?(&peer_has_index?(&1, index))
  end

  @max_active_peers 60

  @spec add(Torrent.hash(), Peer.id(), Peer.reserved(), Peer.Transport.socket()) ::
          DynamicSupervisor.on_start_child()
  def add(hash, id, reserved, socket) do
    if count(hash) >= @max_active_peers do
      {:error, :max_peers}
    else
      case start_peer_child(hash, id, reserved, socket) do
        {:ok, _pid} = ok ->
          active = count(hash)
          Logger.debug("peer connected hash=#{Torrent.hex_encoded_hash(hash)} active=#{active}")
          ok

        other ->
          other
      end
    end
  end

  defp start_peer_child(hash, id, reserved, socket) do
    DynamicSupervisor.start_child(via(hash), {Peer, [id, socket, reserved]})
  catch
    :exit, _ -> {:error, :noproc}
  end

  # Short timeout for batched unchoke probes from the download pump — a stuck
  # peer must not block the controller; treat failures like choked (not counted).
  @unchoked_probe_timeout 100

  @doc false
  @spec unchoked_for_us_count(Torrent.hash()) :: non_neg_integer()
  def unchoked_for_us_count(hash) do
    case GenServer.whereis(via(hash)) do
      nil ->
        0

      _ ->
        hash
        |> peer_pids()
        |> Enum.count(&peer_unchoked_for_us?/1)
    end
  catch
    :exit, _ -> 0
  end

  @doc """
  Bitfields of the peers that unchoke us and have none of the `active` pieces.
  """
  @spec idle_unchoked_bitfields(Torrent.hash(), [Torrent.index()]) :: [binary() | :all]
  def idle_unchoked_bitfields(hash, active) do
    hash
    |> peer_pids()
    |> Enum.flat_map(&idle_unchoked_bitfield(&1, active))
  end

  defp idle_unchoked_bitfield(pid, active) do
    with key when is_tuple(key) <- Peer.get_key(pid),
         {:ok, bitfield} <- Peer.Controller.idle_bitfield(key, active) do
      [bitfield]
    else
      _ -> []
    end
  catch
    :exit, _ -> []
  end

  @spec count(Torrent.hash()) :: non_neg_integer()
  def count(hash) do
    case GenServer.whereis(via(hash)) do
      nil ->
        0

      _ ->
        DynamicSupervisor.count_children(via(hash)).active
    end
  catch
    :exit, _ -> 0
  end

  @doc false
  @spec disconnect_all(Torrent.hash()) :: :ok
  def disconnect_all(hash), do: Disconnect.all(hash)

  @doc false
  @spec evict_peers(Torrent.hash(), [pid()]) :: :ok
  def evict_peers(_hash, pids) when is_list(pids) do
    Enum.each(pids, &Peer.disconnect(&1, {:shutdown, :resource_limit}))
    :ok
  end

  @spec peer_supervisors(Torrent.hash()) :: [pid()]
  def peer_supervisors(hash), do: peer_pids(hash)

  defp each_childred(hash, fun) do
    hash
    |> peer_pids()
    |> Enum.each(fun)
  end

  @spec peer_seeder_rank(pid()) :: 0 | 1 | 2
  defp peer_seeder_rank(pid) do
    case Peer.get_key(pid) do
      key when is_tuple(key) ->
        if peer_seeder?(key), do: 0, else: 1

      _ ->
        2
    end
  end

  @spec peer_seeder?(Peer.key()) :: boolean()
  defp peer_seeder?(key) do
    Peer.Controller.seeder?(key)
  catch
    :exit, _ -> false
  end

  @spec peer_pids(Torrent.hash()) :: [pid()]
  defp peer_pids(hash) do
    via(hash)
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn
      {_id, pid, _type, _modules} when is_pid(pid) -> [pid]
      _ -> []
    end)
  catch
    :exit, _ -> []
  end

  @spec safe_rank(pid()) :: [Peer.Controller.State.rank()]
  defp safe_rank(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        case Peer.rank(pid) do
          nil -> []
          rank -> [rank]
        end
      catch
        :exit, _ -> []
      end
    else
      []
    end
  end

  @spec split_unchoke_slots([Peer.Controller.State.rank()]) ::
          {[Peer.Controller.State.rank()], [Peer.Controller.State.rank()]}
  defp split_unchoke_slots([]), do: {[], []}

  defp split_unchoke_slots(ranks) do
    {most_uploaded, list} = Enum.split(ranks, 5)

    case list do
      [] ->
        {most_uploaded, []}

      _ ->
        index = Enum.random(0..(length(list) - 1))
        {optimistic, rest} = List.pop_at(list, index)
        {[optimistic | most_uploaded], rest}
    end
  end

  @spec safe_peer_op((-> term())) :: :ok
  defp safe_peer_op(fun) do
    _ = fun.()
    :ok
  catch
    :exit, _ -> :ok
  end

  @spec peer_unchoked_for_us?(pid()) :: boolean()
  defp peer_unchoked_for_us?(pid) when is_pid(pid) do
    with key when is_tuple(key) <- Peer.get_key(pid),
         %{choke_me?: false} <- safe_unchoked_probe(key) do
      true
    else
      _ -> false
    end
  end

  @spec safe_unchoked_probe(Peer.key()) :: map() | :error
  defp safe_unchoked_probe(key) do
    GenServer.call(
      {:via, Registry, {Registry, {key, Peer.Controller}}},
      :eviction_info,
      @unchoked_probe_timeout
    )
  catch
    :exit, _ -> :error
  end

  @spec peer_has_index?(pid(), Torrent.index()) :: boolean()
  defp peer_has_index?(pid, index) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        case Registry.keys(Registry, pid) do
          [{key, Peer}] -> Peer.Controller.has_index?(key, index)
          _ -> false
        end
      catch
        :exit, _ -> false
      end
    else
      false
    end
  end
end
