defmodule UTPCorrectnessTest do
  # Regression tests for a batch of uTP off-spec behaviours diagnosed
  # 2026-07-17 and fixed 2026-07-18:
  #
  #   1. check_timeouts doubled `timeout_ms` for every timed-out packet in one
  #      reduce pass (libutp does one back-off per collision event).
  #   2. Fast retransmit only fired on the 4th duplicate ACK because dup_acks
  #      was incremented after process_acks read it (should fire on the 3rd).
  #   3. Selective-ACK punched holes into `unacked`, then the next cumulative
  #      ACK skipped legitimate acknowledgements because the old code assumed
  #      a contiguous range from seq_nr - in_flight.
  #   4. LEDBAT used a 240-sample cap instead of a wall-clock 2-minute window,
  #      and had no hard `max_window` ceiling.
  #   5. `transmit/5` reset tx_count to 1 on every retransmit, making the
  #      give-up branch (tx_count >= 10) unreachable.
  # Uses the application-wide named Dispatcher/ETS table. In particular it
  # must not overlap UTPDispatcherShutdownTest, which deliberately removes that
  # table to reproduce application teardown ordering.
  use ExUnit.Case, async: false

  alias UTP.{LEDBAT, Packet}

  # ---------- LEDBAT: 2-minute window ----------
  test "LEDBAT ages samples out of the base_delay window after 2 minutes" do
    led = LEDBAT.new()

    now = System.monotonic_time(:millisecond)
    # A very small (fast) delay recorded 3 minutes ago should be dropped so
    # the current 100 ms sample becomes the new base rather than a 3-minute-
    # old outlier.
    stale_sample = {1_000, now - 180_000}
    led = %{led | delay_samples: [stale_sample], base_delay: 1_000}

    led = LEDBAT.record_delay(led, 100_000)

    assert led.base_delay == 100_000
    assert length(led.delay_samples) == 1
  end

  test "LEDBAT max_window is bounded by the hard ceiling" do
    led = LEDBAT.new()
    # Bypass slow-start so we exercise the proportional-gain branch.
    led = %{led | slow_start: false, max_window: 900_000, last_off_target: 100_000}

    # Repeatedly grow with a huge peer_wnd — under the old code max_window
    # would ramp unbounded. Now it must be capped ~= 1 MiB.
    led =
      Enum.reduce(1..200, led, fn _, acc ->
        LEDBAT.grow_window(acc, acc.max_window, 10_000_000)
      end)

    assert led.max_window <= 1_048_576
  end

  test "LEDBAT slow-start doubles the window until off_target flips negative" do
    led = LEDBAT.new()
    assert led.slow_start
    initial = led.max_window
    # off_target > 0 means queue is empty → keep growing.
    led = %{led | last_off_target: 90_000}
    led = LEDBAT.grow_window(led, 0, 100_000)
    assert led.max_window > initial
    assert led.slow_start

    # Once queue starts filling, slow start ends and we fall through to the
    # LEDBAT proportional branch.
    led = %{led | last_off_target: -1000, max_window: 65_536}
    led2 = LEDBAT.grow_window(led, 65_536, 65_536)
    refute led2.slow_start
  end

  # ---------- Connection: the send window never deadlocks ----------
  # LEDBAT can shrink max_window below one packet, even to zero. With nothing
  # in flight no ACK will ever come to grow it again, so a packet must still go
  # out (BEP 29 never stops a sender for good).
  for window <- [0, 593] do
    # More than the window holds, so the packet size has to follow it.
    test "a max_window of #{window} still sends when nothing is in flight" do
      {pid, udp, peer_udp} = connected(31_100 + unquote(window))

      :sys.replace_state(pid, fn state ->
        %{state | led: %{state.led | max_window: unquote(window)}}
      end)

      :ok = GenServer.call(pid, {:send, :binary.copy(<<7>>, 1_000)})

      assert {:ok, {_, _, wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
      assert {:ok, %{type: type}, payload, _} = Packet.decode(wire)
      assert type == Packet.st_data()
      assert payload != <<>>

      :gen_udp.close(udp)
      :gen_udp.close(peer_udp)
    end
  end

  test "a retransmitted packet is counted in flight only once" do
    {pid, udp, peer_udp} = connected(31_900)

    :ok = GenServer.call(pid, {:send, :binary.copy(<<7>>, 68)})
    assert %{cur_window: 68, unacked: unacked, seq_nr: next} = :sys.get_state(pid)
    [seq] = Map.keys(unacked)

    # Make the packet look long overdue, so the next tick resends it.
    :sys.replace_state(pid, fn state ->
      {type, payload, _sent, count, bytes} = state.unacked[seq]
      overdue = System.monotonic_time(:millisecond) - 60_000
      %{state | unacked: %{seq => {type, payload, overdue, count, bytes}}}
    end)

    {:ok, _first_send} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, :tick)
    assert {:ok, {_, _, wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert {:ok, %{seq_nr: ^seq}, <<_::binary-size(68)>>, _} = Packet.decode(wire)
    assert %{cur_window: 68, seq_nr: ^next} = :sys.get_state(pid)

    :gen_udp.close(udp)
    :gen_udp.close(peer_udp)
  end

  # While the peer is sending us data, every one of its packets repeats the
  # ack_nr. That is not a duplicate ACK, and counting it as one resent a lost
  # request with each block until the connection gave up.
  test "data packets repeating an ack_nr do not fast-retransmit" do
    {pid, udp, peer_udp} = connected(31_910)
    {seq, ack_before} = send_one(pid, peer_udp)

    for offset <- 0..19 do
      header = packet(Packet.st_data(), 31_910, Packet.seq_add(4000, offset), ack_before)
      send(pid, {:utp_packet, header, <<offset>>, []})
    end

    assert %{unacked: %{^seq => {_, _, _, 1, _}}} = :sys.get_state(pid)
    assert data_packets(peer_udp) == 0

    :gen_udp.close(udp)
    :gen_udp.close(peer_udp)
  end

  test "repeated duplicate ACKs resend a lost packet only once" do
    {pid, udp, peer_udp} = connected(31_920)
    {seq, ack_before} = send_one(pid, peer_udp)

    for _ <- 1..20 do
      send(pid, {:utp_packet, packet(Packet.st_state(), 31_920, 4000, ack_before), <<>>, []})
    end

    assert %{unacked: %{^seq => {_, _, _, 2, _}}} = :sys.get_state(pid)
    assert data_packets(peer_udp) == 1

    :gen_udp.close(udp)
    :gen_udp.close(peer_udp)
  end

  # Sends one data packet; returns its seq and the ack_nr that does not cover it.
  defp send_one(pid, peer_udp) do
    :ok = GenServer.call(pid, {:send, <<1, 2, 3>>})
    {:ok, {_, _, wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    {:ok, %{seq_nr: seq}, _, _} = Packet.decode(wire)
    {seq, Packet.seq_add(seq, -1)}
  end

  # Data packets already waiting on `socket`.
  defp data_packets(socket, count \\ 0) do
    case :gen_udp.recv(socket, 0, 0) do
      {:ok, {_, _, wire}} ->
        {:ok, %{type: type}, _, _} = Packet.decode(wire)
        data_packets(socket, count + if(type == Packet.st_data(), do: 1, else: 0))

      {:error, :timeout} ->
        count
    end
  end

  defp connected(recv_id) do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_, port}} = :inet.sockname(peer_udp)

    {:ok, {:utp, pid}} =
      UTP.Connection.start_client(udp, {127, 0, 0, 1}, port, conn_id: recv_id)

    {:ok, _syn} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, {:utp_packet, packet(Packet.st_state(), recv_id, 4000, 1), <<>>, []})
    :ok = UTP.Connection.await_connected({:utp, pid}, 1_000)
    {:ok, _state_ack} = :gen_udp.recv(peer_udp, 0, 1_000)
    {pid, udp, peer_udp}
  end

  # ---------- Connection: selective-ACK + cumulative-ACK interplay ----------
  test "out-of-order receive emits the BEP 29 selective ACK bitmask" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    ip = {127, 0, 0, 1}
    recv_id = 31_001
    peer_seq = 4000

    assert {:ok, {:utp, pid}} =
             UTP.Connection.start_client(udp, ip, peer_port, conn_id: recv_id)

    assert {:ok, {_ip, _port, syn_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert {:ok, %{type: syn_type}, <<>>, []} = Packet.decode(syn_wire)
    assert syn_type == Packet.st_syn()

    handshake = packet(Packet.st_state(), recv_id, peer_seq, 1)
    send(pid, {:utp_packet, handshake, <<>>, []})
    assert :ok = UTP.Connection.await_connected({:utp, pid}, 1_000)
    assert {:ok, {_ip, _port, _state_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    # Receive packets 1, 2, 4 and 5 relative to this stream, leaving packet 3
    # as the implicit ack_nr + 1 hole. Bits zero and one therefore ACK packets
    # 4 and 5, yielding <<0b00000011, 0, 0, 0>>.
    for offset <- [0, 1] do
      header = packet(Packet.st_data(), recv_id, Packet.seq_add(peer_seq, offset), 1)
      send(pid, {:utp_packet, header, <<offset>>, []})
      assert {:ok, {_ip, _port, _ack}} = :gen_udp.recv(peer_udp, 0, 1_000)
    end

    for offset <- [3, 4] do
      header = packet(Packet.st_data(), recv_id, Packet.seq_add(peer_seq, offset), 1)
      send(pid, {:utp_packet, header, <<offset>>, []})
      assert {:ok, {_ip, _port, ack_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
      assert {:ok, decoded, <<>>, extensions} = Packet.decode(ack_wire)

      if offset == 4 do
        assert decoded.ack_nr == Packet.seq_add(peer_seq, 1)
        assert extensions == [{:selective_ack, <<0b00000011, 0, 0, 0>>}]

        assert Packet.selective_ack_acks(decoded, extensions) == [
                 Packet.seq_add(peer_seq, 3),
                 Packet.seq_add(peer_seq, 4)
               ]
      end
    end

    :ok = UTP.Connection.close({:utp, pid})
    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
  end

  test "three later selective ACKs fast-retransmit every preceding hole" do
    initial = %UTP.Connection{
      udp_socket: :placeholder,
      peer_ip: {127, 0, 0, 1},
      peer_port: 0,
      recv_conn_id: 0,
      send_conn_id: 0,
      seq_nr: 15,
      ack_nr: 0,
      last_peer_ack: 8,
      unacked: %{
        10 => {Packet.st_data(), <<10>>, 0, 1, 1},
        11 => {Packet.st_data(), <<11>>, 0, 1, 1},
        12 => {Packet.st_data(), <<12>>, 0, 1, 1},
        13 => {Packet.st_data(), <<13>>, 0, 1, 1},
        14 => {Packet.st_data(), <<14>>, 0, 1, 1}
      },
      cur_window: 5,
      led: LEDBAT.new()
    }

    hdr = packet(Packet.st_state(), 0, 100, 9)
    bitmask = <<0b00001110, 0, 0, 0>>
    state = run_packet(initial, hdr, [{:selective_ack, bitmask}])

    assert %{
             10 => {data_type, <<10>>, _sent_10, 2, 1},
             11 => {data_type, <<11>>, _sent_11, 2, 1}
           } =
             state.unacked

    assert data_type == Packet.st_data()
    refute Map.has_key?(state.unacked, 12)
    refute Map.has_key?(state.unacked, 13)
    refute Map.has_key?(state.unacked, 14)
  end

  test "a timed-out queued FIN retransmits as ST_FIN" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    recv_id = 31_002
    peer_seq = 5000

    assert {:ok, {:utp, pid} = socket} =
             UTP.Connection.start_client(udp, {127, 0, 0, 1}, peer_port, conn_id: recv_id)

    assert {:ok, {_ip, _port, _syn}} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, {:utp_packet, packet(Packet.st_state(), recv_id, peer_seq, 1), <<>>, []})
    assert :ok = UTP.Connection.await_connected(socket, 1_000)
    assert {:ok, {_ip, _port, _handshake_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    :ok = UTP.Connection.close(socket)
    assert {:ok, {_ip, _port, first_fin_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert {:ok, first_fin, <<>>, []} = Packet.decode(first_fin_wire)
    assert first_fin.type == Packet.st_fin()

    :sys.replace_state(pid, fn state ->
      {type, payload, _sent_ms, tx_count, bytes} = Map.fetch!(state.unacked, first_fin.seq_nr)

      unacked =
        Map.put(
          state.unacked,
          first_fin.seq_nr,
          {type, payload, System.monotonic_time(:millisecond) - 1_000, tx_count, bytes}
        )

      %{state | unacked: unacked, timeout_ms: 500}
    end)

    send(pid, :tick)
    assert {:ok, {_ip, _port, retry_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert {:ok, retried, <<>>, []} = Packet.decode(retry_wire)
    assert retried.type == Packet.st_fin()
    assert retried.seq_nr == first_fin.seq_nr

    GenServer.stop(pid, :normal)
    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
  end

  test "an inbound ST_FIN provokes our own ST_FIN response" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    recv_id = 31_003
    peer_seq = 6000

    assert {:ok, {:utp, pid} = socket} =
             UTP.Connection.start_client(udp, {127, 0, 0, 1}, peer_port, conn_id: recv_id)

    assert {:ok, {_ip, _port, _syn}} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, {:utp_packet, packet(Packet.st_state(), recv_id, peer_seq, 1), <<>>, []})
    assert :ok = UTP.Connection.await_connected(socket, 1_000)
    assert {:ok, {_ip, _port, _handshake_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    send(pid, {:utp_packet, packet(Packet.st_fin(), recv_id, peer_seq, 1), <<>>, []})
    assert {:ok, {_ip, _port, response_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert {:ok, response, <<>>, []} = Packet.decode(response_wire)
    assert response.type == Packet.st_fin()
    assert response.ack_nr == peer_seq

    GenServer.stop(pid, :normal)
    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
  end

  test "a locally closed connection is reaped if the peer ACKs but never sends FIN" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    recv_id = 31_006
    peer_seq = 6500

    assert {:ok, {:utp, pid} = socket} =
             UTP.Connection.start_client(udp, {127, 0, 0, 1}, peer_port, conn_id: recv_id)

    assert {:ok, {_ip, _port, _syn}} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, {:utp_packet, packet(Packet.st_state(), recv_id, peer_seq, 1), <<>>, []})
    assert :ok = UTP.Connection.await_connected(socket, 1_000)
    assert {:ok, {_ip, _port, _handshake_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    :ok = UTP.Connection.close(socket)
    assert {:ok, {_ip, _port, fin_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert {:ok, fin, <<>>, []} = Packet.decode(fin_wire)
    assert fin.type == Packet.st_fin()

    send(pid, {
      :utp_packet,
      packet(Packet.st_state(), recv_id, peer_seq, fin.seq_nr),
      <<>>,
      []
    })

    assert {:ok, {_ip, _port, _fin_ack_response}} = :gen_udp.recv(peer_udp, 0, 1_000)
    assert %{fin_sent: true, eof_seq: nil, unacked: %{}} = :sys.get_state(pid)

    for _ <- 1..3 do
      age_idle_connection(pid)
      send(pid, :tick)
      assert {:ok, {_ip, _port, probe_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
      assert {:ok, %{type: probe_type}, <<>>, []} = Packet.decode(probe_wire)
      assert probe_type == Packet.st_state()
    end

    ref = Process.monitor(pid)
    age_idle_connection(pid)
    send(pid, :tick)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_500

    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
  end

  test "an unanswered idle zero-window connection is probed and reaped" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    recv_id = 31_004
    peer_seq = 7000

    assert {:ok, {:utp, pid} = socket} =
             UTP.Connection.start_client(udp, {127, 0, 0, 1}, peer_port, conn_id: recv_id)

    assert {:ok, {_ip, _port, _syn}} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, {:utp_packet, packet(Packet.st_state(), recv_id, peer_seq, 1), <<>>, []})
    assert :ok = UTP.Connection.await_connected(socket, 1_000)
    assert {:ok, {_ip, _port, _handshake_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    zero_window = %{packet(Packet.st_state(), recv_id, peer_seq, 1) | wnd_size: 0}
    send(pid, {:utp_packet, zero_window, <<>>, []})
    assert {:ok, {_ip, _port, _zero_window_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    for expected_count <- 1..3 do
      age_idle_connection(pid)
      send(pid, :tick)
      assert {:ok, {_ip, _port, probe_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
      assert {:ok, probe, <<>>, []} = Packet.decode(probe_wire)
      assert probe.type == Packet.st_state()
      assert :sys.get_state(pid).activity.idle_probe_count == expected_count
    end

    ref = Process.monitor(pid)
    age_idle_connection(pid)
    send(pid, :tick)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_500

    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
  end

  test "an idle zero-window connection survives when the peer answers probes" do
    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    recv_id = 31_005
    peer_seq = 8000

    assert {:ok, {:utp, pid} = socket} =
             UTP.Connection.start_client(udp, {127, 0, 0, 1}, peer_port, conn_id: recv_id)

    assert {:ok, {_ip, _port, _syn}} = :gen_udp.recv(peer_udp, 0, 1_000)
    send(pid, {:utp_packet, packet(Packet.st_state(), recv_id, peer_seq, 1), <<>>, []})
    assert :ok = UTP.Connection.await_connected(socket, 1_000)
    assert {:ok, {_ip, _port, _handshake_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    zero_window = %{packet(Packet.st_state(), recv_id, peer_seq, 1) | wnd_size: 0}
    send(pid, {:utp_packet, zero_window, <<>>, []})
    assert {:ok, {_ip, _port, _zero_window_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)

    for _ <- 1..4 do
      age_idle_connection(pid)
      send(pid, :tick)
      assert {:ok, {_ip, _port, probe_wire}} = :gen_udp.recv(peer_udp, 0, 1_000)
      assert {:ok, %{type: probe_type}, <<>>, []} = Packet.decode(probe_wire)
      assert probe_type == Packet.st_state()

      send(pid, {:utp_packet, zero_window, <<>>, []})
      assert {:ok, {_ip, _port, _response_ack}} = :gen_udp.recv(peer_udp, 0, 1_000)
      assert %{closed: false, activity: %{idle_probe_count: 0}} = :sys.get_state(pid)
    end

    assert Process.alive?(pid)
    TestSupport.Sync.safe_stop(pid)
    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
  end

  test "cumulative ack still fires after selective-ack punches holes in unacked" do
    # Drive process_acks directly via the private helper by constructing a
    # state that mirrors "we've sent 8..12, peer selective-acked 10, next
    # packet arrives with a higher cumulative ack".
    initial = %UTP.Connection{
      udp_socket: :placeholder,
      peer_ip: {127, 0, 0, 1},
      peer_port: 0,
      recv_conn_id: 0,
      send_conn_id: 0,
      seq_nr: 13,
      unacked: %{
        8 => {Packet.st_data(), <<0>>, 0, 1, 1},
        9 => {Packet.st_data(), <<0>>, 0, 1, 1},
        10 => {Packet.st_data(), <<0>>, 0, 1, 1},
        11 => {Packet.st_data(), <<0>>, 0, 1, 1},
        12 => {Packet.st_data(), <<0>>, 0, 1, 1}
      },
      cur_window: 5,
      led: LEDBAT.new()
    }

    hdr = %Packet{
      type: Packet.st_state(),
      version: 1,
      extension: 0,
      conn_id: 0,
      timestamp: 0,
      timestamp_difference: 0,
      wnd_size: 65_536,
      seq_nr: 100,
      ack_nr: 9
    }

    # Selective-ack seqs 11 and 12 (offsets 2 and 3 relative to ack_nr).
    # Header ack_nr=9 → cumulative acks {8, 9}. Combined result: only 10 left.
    bitmask = <<0b0011::size(8)>>
    state = run_packet(initial, hdr, [{:selective_ack, bitmask}])
    assert Map.keys(state.unacked) == [10]

    # A follow-up packet with ack_nr=10 cumulative-acks the last remaining seq.
    # Under the old contiguous-assumption bug, base was derived from
    # (seq_nr - in_flight) and this ack was skipped as out-of-range.
    hdr2 = %{hdr | ack_nr: 10}
    state = run_packet(state, hdr2, [])
    assert state.unacked == %{}
  end

  # process_acks/3 is private — reach it by shoving state into a live
  # GenServer and sending a packet through the regular handle_info entry.
  defp run_packet(state, header, extensions) do
    unless Process.whereis(UTP.Dispatcher) do
      {:ok, _} = UTP.Dispatcher.start_link([])
    end

    {:ok, udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, peer_udp} = :gen_udp.open(0, [:binary, active: false])
    {:ok, {_peer_ip, peer_port}} = :inet.sockname(peer_udp)
    state = %{state | udp_socket: udp, peer_port: peer_port, phase: :connected}

    {:ok, pid} = GenServer.start(UTP.Connection, state)
    :sys.replace_state(pid, fn _ -> state end)
    send(pid, {:utp_packet, header, <<>>, extensions})
    TestSupport.Sync.sync(pid)
    result = :sys.get_state(pid)
    GenServer.stop(pid, :normal)
    :gen_udp.close(peer_udp)
    :gen_udp.close(udp)
    result
  end

  defp packet(type, conn_id, seq_nr, ack_nr) do
    %Packet{
      type: type,
      version: 1,
      extension: 0,
      conn_id: conn_id,
      timestamp: 1,
      timestamp_difference: 0,
      wnd_size: 65_536,
      seq_nr: seq_nr,
      ack_nr: ack_nr
    }
  end

  defp age_idle_connection(pid) do
    :sys.replace_state(pid, fn state ->
      if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
      old = System.monotonic_time(:millisecond) - 120_000

      %{
        state
        | activity: %{state.activity | last_send_ms: old, last_recv_ms: old},
          timer_ref: nil
      }
    end)
  end
end
