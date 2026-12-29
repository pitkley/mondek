# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationTransactions do
  @moduledoc """
  Bound simultaneous delivery transactions before checking out connections.
  Reserve one permit for Immediate work while a page can be admitted. Never
  hold a slot over I/O. Both classes share a single permit in degraded mode.
  """
  use GenServer
  alias Mondek.Repo

  def start_link(_) do
    slots = min(4, max(1, div(Repo.config()[:pool_size] || 12, 2)))
    GenServer.start_link(__MODULE__, slots, name: __MODULE__)
  end

  def reserve(enabled), do: GenServer.call(__MODULE__, {:reserve, enabled})

  def record_admission(outcome)
      when outcome in [
             :budget,
             :server_cancel,
             :frozen,
             :changed,
             :owner_busy,
             :lock_timeout,
             :other,
             :contention_release
           ],
      do: GenServer.cast(__MODULE__, {:admission, outcome})

  def status, do: GenServer.call(__MODULE__, :status)

  # Legacy receipts have no timeout replay protocol.
  def transaction(fun), do: run(:routine, fun)

  def transaction(class, fun) when class in [:routine, :immediate], do: timed(class, fun)

  def transaction({kind, %MapSet{}} = class, fun) when kind in [:rescue, :collect],
    do: timed(class, fun)

  defp timed(class, fun) do
    run(class, fn ->
      Repo.query!("SET LOCAL lock_timeout = '60ms'")
      fun.()
    end)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :lock_not_available,
        do: {:error, :notification_lock_timeout},
        else: reraise(error, __STACKTRACE__)
  end

  defp run(class, fun) do
    if Application.get_env(:mondek, :notification_destinations) && !Repo.in_transaction?() do
      {server, ref} = GenServer.call(__MODULE__, {:acquire, class}, :infinity)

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
  def init(slots) do
    reserve = Application.get_env(:mondek, :notification_reserve, false)
    {:ok, %{limit: slots, admission: %{}, active: %{}, waiting: [], reserve: reserve}}
  end

  @impl true
  def handle_call({:acquire, class}, {pid, _} = from, state) do
    request = {Process.monitor(pid), from, class}
    {:noreply, grant(%{state | waiting: state.waiting ++ [request]})}
  end

  def handle_call({:reserve, enabled}, _, state) do
    if state.reserve != enabled, do: Application.put_env(:mondek, :notification_reserve, enabled)
    {:reply, :ok, grant(%{state | reserve: enabled})}
  end

  def handle_call(:status, _, state) do
    {:reply,
     %{
       admission: state.admission,
       limit: state.limit,
       reserved: state.reserve,
       routine: routine(state),
       degraded: state.reserve and state.limit == 1
     }, state}
  end

  @impl true
  def handle_cast({:admission, outcome}, state) do
    {:noreply, update_in(state.admission, &Map.update(&1, outcome, 1, fn n -> n + 1 end))}
  end

  def handle_cast({:release, ref}, state) do
    Process.demonitor(ref, [:flush])
    {:noreply, release(state, ref)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, state), do: {:noreply, release(state, ref)}

  defp release(state, ref) do
    grant(%{
      state
      | active: Map.delete(state.active, ref),
        waiting: List.keydelete(state.waiting, ref, 0)
    })
  end

  defp routine(state), do: Enum.count(state.active, fn {_, class} -> class != :immediate end)

  # An overlapping collector must not overtake a retry that is already
  # waiting for an active collector. Unrelated work can use spare slots.
  defp queued_rescue?([{ref, _, _} | _], ref, _), do: false

  defp queued_rescue?([{_, _, {:rescue, other}} | rest], ref, owners),
    do: not MapSet.disjoint?(other, owners) or queued_rescue?(rest, ref, owners)

  defp queued_rescue?([_ | rest], ref, owners), do: queued_rescue?(rest, ref, owners)

  defp grant(state) when map_size(state.active) >= state.limit, do: state

  defp grant(state) do
    reserved = state.reserve and state.limit > 1 and routine(state) >= state.limit - 1

    next =
      Enum.find(state.waiting, fn
        {_, _, :immediate} ->
          true

        _ when reserved ->
          false

        {ref, _, {kind, owners}} ->
          not queued_rescue?(state.waiting, ref, owners) and
            Enum.all?(state.active, fn
              {_, {other, held}} when :rescue in [kind, other] -> MapSet.disjoint?(held, owners)
              _ -> true
            end)

        _ ->
          true
      end)

    case next do
      nil ->
        state

      {ref, from, class} ->
        GenServer.reply(from, {self(), ref})

        grant(%{
          state
          | active: Map.put(state.active, ref, class),
            waiting: List.delete(state.waiting, next)
        })
    end
  end
end
