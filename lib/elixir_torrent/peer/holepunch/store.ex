defmodule Peer.Holepunch.Store do
  @moduledoc """
  Permanent owner of the hole-punch attempt table.

  ETS tables die with the process that created them; the attempt/backoff state
  must outlive the dialing tasks and connection managers that consult it.

  A row is dropped an hour after its last attempt. The longest cooldown is 32
  minutes, so a live backoff is never cut short; without the sweep the table kept
  one row for every endpoint seen since the start.
  """

  use GenServer

  @table :elixir_torrent_holepunch_pending
  @retention_seconds 60 * 60
  @sweep_ms 60_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, nil}
  def init(_opts) do
    if :ets.info(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table])
    end

    schedule_sweep()
    {:ok, nil}
  end

  @impl GenServer
  @spec handle_info(:sweep, nil) :: {:noreply, nil}
  def handle_info(:sweep, state) do
    oldest = System.monotonic_time(:second) - @retention_seconds
    :ets.select_delete(@table, [{{:_, :"$1", :_}, [{:<, :"$1", oldest}], [true]}])

    schedule_sweep()
    {:noreply, state}
  end

  @spec schedule_sweep() :: reference()
  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
