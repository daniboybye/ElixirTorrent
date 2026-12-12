defmodule PeerDiscovery.AnnounceLifecycleTest do
  @moduledoc """
  Removing a torrent ends its announce process for good. A restart would watch a
  torrent that is gone, exit again, and after a few rounds take the supervisor of
  every other torrent's announce process down with it.
  """
  use ExUnit.Case, async: false

  alias PeerDiscovery.{Announce, AnnouncesSupervisor}

  test "an announce process is not restarted after its torrent stops" do
    hash = :crypto.strong_rand_bytes(20)

    torrent = %Torrent{
      hash: hash,
      metadata: %{"info" => %{"name" => "lifecycle", "private" => 1}},
      left: 1_000,
      last_index: 0,
      last_piece_length: 1_000,
      peer_status: :seed
    }

    start_supervised!(%{id: Torrent.Model, start: {Torrent.Model, :start_link, [torrent]}})
    {:ok, torrent_pid} = Agent.start(fn -> nil end)
    supervisor = Process.whereis(AnnouncesSupervisor)

    {:ok, announce} = PeerDiscovery.register(torrent_pid, torrent)
    ref = Process.monitor(announce)
    :erlang.trace(supervisor, true, [:receive, :procs])

    :ok = Agent.stop(torrent_pid)
    assert_receive {:DOWN, ^ref, :process, ^announce, :normal}

    # Once the supervisor has received the exit, a later call to it returns only
    # after that exit, and any restart, has been handled.
    assert_receive {:trace, ^supervisor, :receive, {:EXIT, ^announce, :normal}}
    _ = DynamicSupervisor.count_children(supervisor)
    delivered = :erlang.trace_delivered(supervisor)
    assert_receive {:trace_delivered, ^supervisor, ^delivered}
    :erlang.trace(supervisor, false, [:receive, :procs])

    refute_received {:trace, ^supervisor, :spawn, _restarted, _mfa}
    assert GenServer.whereis(Announce.name(hash)) == nil
    assert Process.whereis(AnnouncesSupervisor) == supervisor
  end
end
