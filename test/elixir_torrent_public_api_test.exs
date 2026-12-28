defmodule ElixirTorrent.PublicApiTest do
  use ExUnit.Case, async: false

  # A connected peer that has every piece and never sends anything.
  defmodule SeedStub do
    use GenServer

    @spec child_spec(Peer.id()) :: Supervisor.child_spec()
    def child_spec(id),
      do: %{id: __MODULE__, start: {__MODULE__, :start_link, [id]}, restart: :temporary}

    # `Torrent.Swarm` puts the hash in front of the child's own arguments.
    @spec start_link(Torrent.hash(), Peer.id()) :: GenServer.on_start()
    def start_link(hash, id), do: GenServer.start_link(__MODULE__, {Peer, {id, hash}})

    @impl GenServer
    def init({role, key}) do
      {:ok, _} = Registry.register(Registry, {key, role}, nil)
      if role == Peer, do: {:ok, _} = GenServer.start_link(__MODULE__, {Peer.Controller, key})
      {:ok, key}
    end

    @impl GenServer
    def handle_call({:has_index?, _index}, _from, key), do: {:reply, true, key}
    def handle_call(:has_all?, _from, key), do: {:reply, true, key}
    def handle_call(_other, _from, key), do: {:reply, nil, key}

    @impl GenServer
    def handle_cast(_message, key), do: {:noreply, key}
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:elixir_torrent)

    previous_cwd = File.cwd!()
    tmp = Path.join(System.tmp_dir!(), "et_public_api_#{System.unique_integer([:positive])}")
    download_dir = Path.join(tmp, "downloads")
    File.mkdir_p!(download_dir)
    File.cd!(tmp)

    on_exit(fn ->
      File.cd!(previous_cwd)
      File.rm_rf(tmp)
    end)

    %{download_dir: download_dir}
  end

  # Stop only the torrent this test created, and do it by stopping its
  # supervisor rather than through `stop_and_serialize/1`. Two reasons:
  #
  #   * `stop_all_and_serialize/0` walks the *shared* `Torrents` supervisor, so
  #     using it as a teardown makes this module's result depend on torrents
  #     other modules left behind — one half-torn-down torrent there aborts the
  #     whole `Enum.each` and fails every test in this file.
  #   * `stop_and_serialize/1` reads `Torrent.Model`, which is already gone if
  #     the test failed part-way through teardown. Stopping the supervisor
  #     touches no Model and therefore cannot itself raise inside `on_exit`.
  defp cleanup_torrent(hash) do
    on_exit(fn ->
      case Torrents.supervisor_pid(hash) do
        {:ok, pid} -> TestSupport.Sync.safe_stop(pid, 500)
        _ -> :ok
      end
    end)
  end

  test "public API drives download, stats, persistence, resume, and removal", %{
    download_dir: download_dir
  } do
    {path, hash, name} = write_torrent!("public-api.bin", 42)
    cleanup_torrent(hash)

    assert {:ok, supervisor} =
             ElixirTorrent.download(path, download_dir: download_dir, resume: :skip)

    assert {:ok, ^supervisor} = Torrents.supervisor_pid(hash)
    assert {:ok, ^supervisor} = ElixirTorrent.download(path, download_dir: download_dir)
    assert hash in ElixirTorrent.list()

    assert {:ok, stats} = ElixirTorrent.stats(supervisor)
    assert stats.name == name
    assert stats.downloaded == 0
    assert stats.bytes_size == 42

    assert {:ok, %{left: 42, peer_status: nil}} =
             ElixirTorrent.stats(supervisor, [:left, :peer_status])

    assert [42, 0] = ElixirTorrent.get(supervisor, [:left, :downloaded])

    assert [
             %Torrent.Files.Entry{
               name: ^name,
               length: 42,
               downloaded: 0,
               complete?: false
             } = file
           ] = ElixirTorrent.list_files(hash)

    assert file.progress == 0.0

    assert :ok = ElixirTorrent.stop_and_serialize(hash)
    refute hash in ElixirTorrent.list()
    assert {:error, :not_found} = Torrents.supervisor_pid(hash)
    assert {:ok, session} = Torrent.Session.load(hash)
    assert session.left == 42

    assert {:ok, resumed} = ElixirTorrent.download(path, download_dir: download_dir)
    refute resumed == supervisor
    assert hash in ElixirTorrent.list()

    data_path = Path.join(download_dir, name)
    File.write!(data_path, :binary.copy(<<0>>, 42))
    assert File.regular?(data_path)

    assert :ok = ElixirTorrent.remove(hash, delete_data: true)
    refute hash in ElixirTorrent.list()
    refute File.exists?(data_path)
    assert :error = Torrent.Session.load(hash)

    assert :ok = ElixirTorrent.stop_and_serialize(hash)
  end

  test "stop_all_and_serialize persists every active torrent", %{download_dir: download_dir} do
    {path_a, hash_a, _} = write_torrent!("all-a.bin", 11)
    {path_b, hash_b, _} = write_torrent!("all-b.bin", 17)
    cleanup_torrent(hash_a)
    cleanup_torrent(hash_b)

    assert {:ok, _} = ElixirTorrent.download(path_a, download_dir: download_dir, resume: :skip)
    assert {:ok, _} = ElixirTorrent.download(path_b, download_dir: download_dir, resume: :skip)
    active = MapSet.new(ElixirTorrent.list())
    assert MapSet.subset?(MapSet.new([hash_a, hash_b]), active)

    assert :ok = ElixirTorrent.stop_all_and_serialize()
    refute hash_a in ElixirTorrent.list()
    refute hash_b in ElixirTorrent.list()
    assert {:ok, _} = Torrent.Session.load(hash_a)
    assert {:ok, _} = Torrent.Session.load(hash_b)
  end

  # Quitting the app gives it a few seconds. The sessions used to be written one
  # torrent at a time, each after its own `stopped` announce, so a slow tracker cost
  # every torrent the pieces it verified since its last checkpoint.
  test "stop_all_and_serialize saves every session before it waits for a tracker", %{
    download_dir: download_dir
  } do
    hashes =
      for {name, length} <- [{"slow-a.bin", 11}, {"slow-b.bin", 17}] do
        {path, hash, _} = write_torrent!(name, length)
        cleanup_torrent(hash)
        assert {:ok, _} = ElixirTorrent.download(path, download_dir: download_dir, resume: :skip)
        become_announce_worker(hash)
        hash
      end

    stop = Task.async(fn -> ElixirTorrent.stop_all_and_serialize() end)

    # Neither announce is answered until both have arrived.
    calls =
      for _ <- hashes do
        assert_receive {:"$gen_call", from, :stopped_announce}, 5_000
        from
      end

    for hash <- hashes, do: assert({:ok, _} = Torrent.Session.load(hash))

    Enum.each(calls, &GenServer.reply(&1, :ok))
    assert :ok = Task.await(stop, 10_000)
    for hash <- hashes, do: refute(hash in ElixirTorrent.list())
  end

  # Seen live: the trackers held a stopping torrent for 15 seconds, a peer connected
  # meanwhile, and the controller crashed on the piece supervisor that was gone.
  test "a torrent that is stopping starts no piece when a peer kicks it", %{
    download_dir: download_dir
  } do
    {path, hash, _} = write_torrent!("kicked.bin", 11)
    cleanup_torrent(hash)
    assert {:ok, _} = ElixirTorrent.download(path, download_dir: download_dir, resume: :skip)
    become_announce_worker(hash)

    Torrent.PiecesStatistic.inc(hash, 0)
    [{controller, _}] = Registry.lookup(Registry, {hash, Torrent.Controller})
    ref = Process.monitor(controller)

    stop = Task.async(fn -> ElixirTorrent.stop_and_serialize(hash) end)
    assert_receive {:"$gen_call", from, :stopped_announce}, 5_000
    assert GenServer.whereis({:via, Registry, {Registry, {hash, Torrent.Downloads}}}) == nil

    swarm = {:via, Registry, {Registry, {hash, Torrent.Swarm}}}
    {:ok, _} = DynamicSupervisor.start_child(swarm, {SeedStub, Peer.id()})
    assert Torrent.Swarm.any_has_piece?(hash, 0)
    :ok = Torrent.Controller.kick(hash)
    _ = :sys.get_state(controller)
    refute_received {:DOWN, ^ref, :process, _, _}

    GenServer.reply(from, :ok)
    assert :ok = Task.await(stop, 10_000)
  end

  test "stop_all_and_serialize saves the others when one torrent has lost its Model", %{
    download_dir: download_dir
  } do
    {path_a, hash_a, _} = write_torrent!("dead-a.bin", 11)
    {path_b, hash_b, _} = write_torrent!("alive-b.bin", 17)
    cleanup_torrent(hash_a)
    cleanup_torrent(hash_b)

    assert {:ok, dead} = ElixirTorrent.download(path_a, download_dir: download_dir, resume: :skip)
    assert {:ok, _} = ElixirTorrent.download(path_b, download_dir: download_dir, resume: :skip)
    assert :ok = Supervisor.terminate_child(dead, Torrent.Model)

    assert :ok = ElixirTorrent.stop_all_and_serialize()
    assert {:ok, _} = Torrent.Session.load(hash_b)
    refute hash_b in ElixirTorrent.list()
  end

  test "public API reports invalid pids and malformed magnets" do
    assert {:error, :torrent_not_found} = ElixirTorrent.stats(self())
    assert {:error, _reason} = ElixirTorrent.download_magnet("not-a-magnet")
  end

  # Takes the place of the torrent's announce worker, so the test decides when the
  # `stopped` announce is answered.
  defp become_announce_worker(hash) do
    key = {hash, PeerDiscovery.Announce}
    [{worker, _}] = Registry.lookup(Registry, key)
    :ok = DynamicSupervisor.terminate_child(PeerDiscovery.AnnouncesSupervisor, worker)
    {:ok, _} = Registry.register(Registry, key, nil)
  end

  defp write_torrent!(name, length) do
    info = %{
      "length" => length,
      "name" => name,
      "piece length" => 16_384,
      "pieces" => :crypto.hash(:sha, :binary.copy(<<0>>, length)),
      "private" => 1
    }

    info_blob = Bento.encode!(info)
    hash = :crypto.hash(:sha, info_blob)
    path = Path.join(File.cwd!(), "#{name}.torrent")
    File.write!(path, Bento.encode!(%{"info" => info}))
    {path, hash, name}
  end
end
