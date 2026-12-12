defmodule DHT.Lookup do
  @moduledoc """
  BEP 5 § Peer lookup — iterative get_peers / find_node shortlist logic (pure functions).

  Maintains the @k closest nodes heard of so far, queries them alpha=3 at a time
  and converges once all of them have been queried. An entry carries the node's
  address: most of the nodes a lookup reaches are never admitted to the routing
  table (their buckets are full), so the table cannot be used to find them again.
  """

  alias DHT.{Compact, RoutingTable}

  @alpha 3
  @k 8

  @type target :: RoutingTable.node_id()
  @type candidate :: RoutingTable.entry() | Compact.contact()
  @type shortlist_entry :: %{
          required(:id) => RoutingTable.node_id(),
          required(:queried?) => boolean(),
          optional(:ip) => :inet.ip_address(),
          optional(:port) => :inet.port_number()
        }

  @doc "Build an initial shortlist of up to `@k` closest nodes from the routing table."
  @spec initial_shortlist(RoutingTable.t() | DHT.RoutingTables.t(), target()) :: [
          shortlist_entry()
        ]
  def initial_shortlist(%{v4: _, v6: _} = tables, target) do
    tables
    |> DHT.RoutingTables.closest(target, @k)
    |> Enum.map(&new_entry/1)
  end

  def initial_shortlist(table, target) do
    table
    |> RoutingTable.closest(target, @k)
    |> Enum.map(&new_entry/1)
  end

  @doc """
  Pick up to `@alpha` unqueried nodes from the shortlist (BEP 5 iterative search).
  """
  @spec next_queries([shortlist_entry()], pos_integer()) ::
          {[shortlist_entry()], [RoutingTable.node_id()]}
  def next_queries(shortlist, alpha \\ @alpha) do
    {pending, _rest} =
      shortlist
      |> Enum.split_with(&(not &1.queried?))

    queries =
      pending
      |> Enum.take(alpha)
      |> Enum.map(& &1.id)

    marked = Enum.map(queries, &%{id: &1, queried?: true})

    {merge_shortlist(shortlist, marked), queries}
  end

  @doc """
  Merge newly discovered nodes into the shortlist, keeping the `@k` closest.

  Entries already in the shortlist keep their `queried?` flag and address. Ids in
  `excluded` (ourselves, nodes that did not answer) are never added.
  """
  @spec merge_nodes(
          [shortlist_entry()],
          [Compact.contact() | RoutingTable.entry()],
          target(),
          MapSet.t()
        ) :: [shortlist_entry()]
  def merge_nodes(shortlist, nodes, target, excluded \\ MapSet.new()) do
    nodes
    |> Enum.reject(&MapSet.member?(excluded, &1.id))
    |> Enum.map(&new_entry/1)
    |> closest_entries(shortlist, target)
  end

  @doc "Remove a node that did not answer, so the next closest one takes its place."
  @spec drop_node([shortlist_entry()], RoutingTable.node_id()) :: [shortlist_entry()]
  def drop_node(shortlist, id), do: Enum.reject(shortlist, &(&1.id == id))

  @doc "Whether iterative search has converged (no unqueried nodes remain)."
  @spec converged?([shortlist_entry()]) :: boolean()
  def converged?(shortlist), do: not Enum.any?(shortlist, &(not &1.queried?))

  @doc """
  Add the closest routing-table nodes for `target` to the current shortlist.

  Keeps the entries the lookup already has, including nodes learned from replies
  that the table did not admit, and picks up nodes that bootstrap has added since
  (BEP 5 § peer lookup).
  """
  @spec refresh_shortlist(
          RoutingTable.t() | DHT.RoutingTables.t(),
          target(),
          [shortlist_entry()],
          MapSet.t()
        ) :: [shortlist_entry()]
  def refresh_shortlist(tables, target, shortlist, excluded \\ MapSet.new()) do
    tables
    |> initial_shortlist(target)
    |> Enum.reject(&MapSet.member?(excluded, &1.id))
    |> closest_entries(shortlist, target)
  end

  @doc "Whether any shortlist entry is closer than all previously queried nodes."
  @spec improved?([shortlist_entry()], [RoutingTable.node_id()], target()) :: boolean()
  def improved?(shortlist, queried, target) do
    case farthest_queried_distance(queried, target) do
      nil ->
        Enum.any?(shortlist, &(not &1.queried?))

      max_dist ->
        Enum.any?(
          shortlist,
          &(not &1.queried? and RoutingTable.distance(&1.id, target) < max_dist)
        )
    end
  end

  @spec merge_shortlist([shortlist_entry()], [shortlist_entry()]) :: [shortlist_entry()]
  defp merge_shortlist(shortlist, updates) do
    updates_by_id = Map.new(updates, &{&1.id, &1})

    Enum.map(shortlist, fn entry ->
      Map.get(updates_by_id, entry.id, entry)
    end)
  end

  @spec closest_entries([shortlist_entry()], [shortlist_entry()], target()) ::
          [shortlist_entry()]
  defp closest_entries(candidates, shortlist, target) do
    (shortlist ++ candidates)
    |> Enum.uniq_by(& &1.id)
    |> Enum.sort_by(&RoutingTable.distance(&1.id, target))
    |> Enum.take(@k)
  end

  @spec new_entry(Compact.contact() | RoutingTable.entry()) :: shortlist_entry()
  defp new_entry(%{id: id, ip: ip, port: port}),
    do: %{id: id, ip: ip, port: port, queried?: false}

  @spec farthest_queried_distance([RoutingTable.node_id()], target()) :: non_neg_integer() | nil
  defp farthest_queried_distance([], _target), do: nil

  defp farthest_queried_distance(queried, target) do
    queried
    |> Enum.map(&RoutingTable.distance(&1, target))
    |> Enum.max()
  end
end
