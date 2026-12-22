# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationTransactions do
  @moduledoc """
  Bound simultaneous delivery transactions before checking out connections.
  Siblings often serialize on the same case lock. Queue their callers locally
  so unrelated ingestion can still use the pool. Never hold a slot over I/O.
  """
  use GenServer
  alias Mondek.Repo

  def start_link(_) do
    slots = min(4, max(1, div(Repo.config()[:pool_size] || 12, 2)))
    GenServer.start_link(__MODULE__, slots, name: __MODULE__)
  end

  def transaction(fun) do
    if Application.get_env(:mondek, :notification_destinations) && !Repo.in_transaction?() do
      {server, ref} = GenServer.call(__MODULE__, :acquire, :infinity)

      try do
        Repo.transaction(fun)
      after
        GenServer.cast(server, {:release, ref})
      end
    else
      Repo.transaction(fun)
    end
  end

  @impl true
  def init(slots), do: {:ok, %{limit: slots, active: MapSet.new(), waiting: :queue.new()}}

  @impl true
  def handle_call(:acquire, {pid, _} = from, state) do
    request = {Process.monitor(pid), from}
    {:noreply, grant(%{state | waiting: :queue.in(request, state.waiting)})}
  end

  @impl true
  def handle_cast({:release, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, release(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, release(state, ref)}

  defp release(state, ref) do
    if MapSet.member?(state.active, ref) do
      grant(%{state | active: MapSet.delete(state.active, ref)})
    else
      %{state | waiting: :queue.filter(fn {r, _} -> r != ref end, state.waiting)}
    end
  end

  defp grant(state) do
    with true <- MapSet.size(state.active) < state.limit,
         {{:value, {ref, from}}, waiting} <- :queue.out(state.waiting) do
      GenServer.reply(from, {self(), ref})
      %{state | active: MapSet.put(state.active, ref), waiting: waiting}
    else
      _ -> state
    end
  end
end
