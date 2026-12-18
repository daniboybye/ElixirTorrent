defmodule DHT.IterativeLookupTest do
  @moduledoc """
  BEP 5 § peer lookup over loopback: the lookup has to walk towards the info-hash
  through nodes named in replies, including ones the routing table refuses.
  """
  use ExUnit.Case, async: true

  alias DHT.{Compact, KRPC, Lookup, RoutingTables, Token}

  @local_id <<0::160>>
  # Top bit set, so every node near it lands in the bucket we fill below.
  @info_hash <<0x80, 0::152>>
  @closer_id <<0x80, 0::144, 1>>
  @peer {203, 0, 113, 5}

  setup do
    {server, _ip, _port} = udp_socket()
    {table_node, ip, table_port} = udp_socket()
    {closer_node, ^ip, closer_port} = udp_socket()

    # Eight good nodes far from the info-hash fill the bucket, as in any real
    # table: a closer node learned later is not admitted.
    ids = for i <- 1..8, do: <<0xF0 + i, 0::152>>

    tables =
      Enum.reduce(ids, RoutingTables.new(@local_id), fn id, acc ->
        RoutingTables.insert(acc, %{id: id, ip: ip, port: table_port},
          now_ms: System.monotonic_time(:millisecond)
        )
      end)

    state = %DHT{
      socket_v4: server,
      socket_v6: nil,
      node_id: @local_id,
      port: 6_881,
      routing_tables: tables,
      tokens: Token.new(),
      peer_store: %{},
      bootstrapped?: true
    }

    %{
      state: state,
      ip: ip,
      table_node: table_node,
      table_port: table_port,
      closer: %{id: @closer_id, ip: ip, port: closer_port},
      closer_node: closer_node
    }
  end

  test "follows a node from a reply that the routing table does not admit", context do
    tag = make_ref()

    {:noreply, state} =
      DHT.handle_call({:get_peers, @info_hash, 5_000}, {self(), tag}, context.state)

    [ref] = Map.keys(state.lookups)

    # The first three table nodes all name the closer node, none has peers.
    {state, queries} = step(state, ref, context.table_node, 3)

    state =
      Enum.reduce(queries, state, fn query, acc ->
        reply(acc, context, context.table_port, query, %{
          nodes: Compact.encode_node(@closer_id, context.ip, context.closer.port)
        })
      end)

    assert RoutingTables.find_entry(state.routing_tables, @closer_id) == nil

    {state, [query]} = step(state, ref, context.closer_node, 1)

    state =
      reply(state, context, context.closer.port, query, %{
        values: [Compact.encode_peer(@peer, 6_889)]
      })

    # The remaining table nodes still have to answer before the search is over.
    drain(state, ref, context)

    assert_receive {^tag, {:ok, [%Peer{ip: @peer, port: 6_889}]}}
  end

  test "a lookup started before bootstrap asks the nodes that bootstrap found", context do
    cold = %{context.state | routing_tables: RoutingTables.new(@local_id)}

    {:noreply, state} =
      DHT.handle_call({:get_peers, @info_hash, 5_000}, {self(), make_ref()}, cold)

    [ref] = Map.keys(state.lookups)
    assert state.lookups[ref].shortlist == []

    # The routers answered between the call and the first step.
    send(self(), {:lookup_step, ref})
    state = %{state | routing_tables: context.state.routing_tables}
    {state, queries} = step(state, ref, context.table_node, 3)

    assert Enum.all?(queries, &(&1.method == :get_peers))
    assert map_size(state.pending) == 3
  end

  test "the node's own bootstrap lookup asks the nodes the table gained", context do
    ref = make_ref()

    lookup = %{
      ref: ref,
      purpose: :bootstrap,
      hash: @local_id,
      shortlist: [],
      peers: [],
      queried: MapSet.new(),
      excluded: MapSet.new([@local_id]),
      timer_ref: make_ref()
    }

    send(self(), {:lookup_step, ref})
    state = %{context.state | lookups: %{ref => lookup}}
    {_state, queries} = step(state, ref, context.table_node, 3)

    assert Enum.all?(queries, &(&1.method == :find_node))
  end

  test "a lookup that could not send a query tries again by itself", context do
    # Every pending slot is taken, so no query leaves and no reply will come.
    busy = Map.new(1..256, &{<<&1::16>>, %{type: :query, method: :ping}})
    state = %{context.state | pending: busy}

    {:noreply, state} =
      DHT.handle_call({:get_peers, @info_hash, 5_000}, {self(), make_ref()}, state)

    [ref] = Map.keys(state.lookups)
    assert_receive {:lookup_step, ^ref}
    {:noreply, _state} = DHT.handle_info({:lookup_step, ref}, state)

    assert_receive {:lookup_step, ^ref}, 2_000
  end

  test "does not finish while a queried node may still reply", context do
    tag = make_ref()

    shortlist = [Map.put(context.closer, :queried?, true)]

    lookup = %{
      ref: ref = make_ref(),
      purpose: :peer_lookup,
      from: {self(), tag},
      hash: @info_hash,
      shortlist: shortlist,
      peers: [%Peer{ip: @peer, port: 6_889}],
      announce_nodes: %{},
      queried: MapSet.new(),
      bootstrap_waits: 0,
      timer_ref: make_ref()
    }

    state = %{
      context.state
      | routing_tables: RoutingTables.new(@local_id),
        lookups: %{ref => lookup},
        pending: %{"aa" => %{lookup_ref: ref, node_id: @closer_id, type: :lookup}}
    }

    {:noreply, waiting} = DHT.handle_info({:lookup_step, ref}, state)

    assert Map.has_key?(waiting.lookups, ref)
    refute_received {^tag, _}
  end

  test "a node that does not answer gives up its place in the shortlist", context do
    {:noreply, state} =
      DHT.handle_call({:get_peers, @info_hash, 5_000}, {self(), make_ref()}, context.state)

    [ref] = Map.keys(state.lookups)
    {state, [query | _]} = step(state, ref, context.table_node, 3)
    silent = state.pending[query.transaction_id].node_id

    {:noreply, state} = DHT.handle_info({:query_timeout, query.transaction_id}, state)
    assert_receive {:lookup_step, ^ref}
    {:noreply, state} = DHT.handle_info({:lookup_step, ref}, state)

    refute Enum.any?(state.lookups[ref].shortlist, &(&1.id == silent))
  end

  test "merge_nodes/4 skips excluded ids and keeps addresses", context do
    excluded = MapSet.new([@local_id])
    nodes = [context.closer, %{context.closer | id: @local_id}]

    assert [%{id: @closer_id, ip: ip, port: port, queried?: false}] =
             Lookup.merge_nodes([], nodes, @info_hash, excluded)

    assert {ip, port} == {context.closer.ip, context.closer.port}
  end

  test "announces only to the eight nodes closest to the info-hash", context do
    {near_node, ip, near_port} = udp_socket()
    {far_node, ^ip, far_port} = udp_socket()
    ref = make_ref()
    near = for i <- 1..8, do: {{10, 0, 0, i}, 6_881}

    shortlist =
      Enum.map([{ip, near_port} | tl(near)], fn {addr, port} ->
        %{id: :crypto.strong_rand_bytes(20), ip: addr, port: port, queried?: true}
      end)

    announce_nodes =
      Map.new([{ip, near_port}, {ip, far_port} | tl(near)], &{&1, "token"})

    lookup = %{
      ref: ref,
      purpose: :announce,
      from: nil,
      hash: @info_hash,
      bt_port: 6_881,
      shortlist: shortlist,
      peers: [%Peer{ip: @peer, port: 6_889}],
      announce_nodes: announce_nodes,
      queried: MapSet.new(),
      bootstrap_waits: 0,
      timer_ref: make_ref()
    }

    state = %{
      context.state
      | routing_tables: RoutingTables.new(@local_id),
        lookups: %{ref => lookup}
    }

    {:noreply, announced} = DHT.handle_info({:lookup_step, ref}, state)

    assert map_size(announced.pending) == 8
    assert {:ok, {_, _, packet}} = :gen_udp.recv(near_node, 0, 1_000)
    assert {:ok, {:query, %{method: :announce_peer}}} = KRPC.decode(packet)
    assert {:error, :timeout} = :gen_udp.recv(far_node, 0, 0)
  end

  # Runs one lookup step and returns the queries it sent to `node`.
  defp step(state, ref, node, count) do
    assert_receive {:lookup_step, ^ref}
    {:noreply, state} = DHT.handle_info({:lookup_step, ref}, state)

    queries =
      for _ <- 1..count do
        {:ok, {_, _, packet}} = :gen_udp.recv(node, 0, 1_000)
        {:ok, {:query, query}} = KRPC.decode(packet)
        query
      end

    {state, queries}
  end

  defp reply(state, context, port, query, body) do
    node_id = state.pending[query.transaction_id].node_id
    response = Map.merge(body, %{transaction_id: query.transaction_id, node_id: node_id})
    packet = KRPC.encode_response(response)

    {:noreply, state} =
      DHT.handle_info({:udp, state.socket_v4, context.ip, port, packet}, state)

    state
  end

  # Answers whatever is still outstanding until the lookup replies to its caller.
  defp drain(state, ref, context) do
    cond do
      not Map.has_key?(state.lookups, ref) ->
        :ok

      tid = Enum.find_value(state.pending, fn {tid, p} -> p[:lookup_ref] == ref && tid end) ->
        port = state.pending[tid].node.port
        drain(reply(state, context, port, %{transaction_id: tid}, %{nodes: ""}), ref, context)

      true ->
        assert_receive {:lookup_step, ^ref}
        {:noreply, state} = DHT.handle_info({:lookup_step, ref}, state)
        drain(state, ref, context)
    end
  end

  defp udp_socket do
    {:ok, socket} = :gen_udp.open(0, [:binary, :inet, active: false, ip: {127, 0, 0, 1}])
    {:ok, {ip, port}} = :inet.sockname(socket)
    on_exit(fn -> :gen_udp.close(socket) end)
    {socket, ip, port}
  end
end
