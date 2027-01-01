# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDispatcher do
  @moduledoc """
  Supervised dispatch capacity. One instance per controller.
  PostgreSQL owns the waiting queue. Neither lane uses a staging or Oban slot.
  """
  use Supervisor
  alias Mondek.NotificationDispatcher.LaneSupervisor

  def defaults, do: %{active: 8, waiting: 32}

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    source = Keyword.fetch!(opts, :source)
    active = Keyword.get(opts, :active, defaults().active)
    waiting = Keyword.get(opts, :waiting, defaults().waiting)

    true =
      (source == :installed or is_nil(source) or match?({module, _} when is_atom(module), source)) and
        active in 1..8 and
        waiting in 0..32

    if is_tuple(source), do: elem(source, 0).recover(source)

    Supervisor.init(
      [
        Supervisor.child_spec({LaneSupervisor, {:omission, source, 2, 0}}, id: :omission),
        Supervisor.child_spec({LaneSupervisor, {:deadline, source, 8, 0}}, id: :deadline),
        Supervisor.child_spec({LaneSupervisor, {:dispatch, source, active, waiting}},
          id: :dispatch
        )
      ],
      strategy: :one_for_one
    )
  end

  # A repeatedly failing HTTP worker must not spend the restart budget of
  # either timer. After a burst, delay only the failing lane's next start.
  defmodule LaneSupervisor do
    @moduledoc false
    use Supervisor
    def start_link(args), do: Supervisor.start_link(__MODULE__, args)
    @impl true
    def init(args) do
      Supervisor.init([{Mondek.NotificationDispatcher.Lane, args}],
        strategy: :one_for_one,
        max_restarts: 8,
        max_seconds: 1
      )
    end
  end

  defmodule Lane do
    @moduledoc false
    use GenServer
    alias Mondek.{NotificationDispatch, Repo}
    require Repo

    def start_link(args) do
      # start_link/1 runs in this lane's own supervisor.
      previous = Process.get(:lane_started_at)

      if previous,
        do: Process.sleep(max(0, 300 - (System.monotonic_time(:millisecond) - previous)))

      Process.put(:lane_started_at, System.monotonic_time(:millisecond))
      GenServer.start_link(__MODULE__, args)
    end

    @impl true
    def init({mode, source, limit, queue}) do
      {:ok, tasks} = Task.Supervisor.start_link()
      send(self(), :start)

      {:ok,
       %{
         mode: mode,
         source: source,
         limit: limit,
         queue: queue,
         due: [],
         running: %{},
         tasks: tasks,
         retry: %{}
       }}
    end

    @impl true
    def handle_info(:start, state) do
      # Activation must be the last fallible supervisor child. Only look for
      # restored work once the replacement has fenced the previous writer.
      cond do
        state.source == :installed and
            Application.get_env(:mondek, :notification_generation) == {-1, nil} ->
          Process.send_after(self(), :start, 20)

        state.source != :installed or
          System.get_env("MONDEK_NOTIFICATION_DECISIONS_CONFIG") not in [nil, ""] or
            outstanding?() ->
          if state.mode == :dispatch and state.source == :installed, do: send(self(), :reload)
          send(self(), :scan)

        true ->
          :ok
      end

      {:noreply, state}
    rescue
      _ in [DBConnection.ConnectionError, Postgrex.Error] ->
        Process.send_after(self(), :start, 500)
        {:noreply, state}
    end

    def handle_info(:reload, state) do
      # Keep private file reads and database retries off the deadline lanes.
      if Mondek.NotificationPublication.configuration() == :unavailable,
        do: Mondek.NotificationPublication.restore()

      Process.send_after(self(), :reload, 500)
      {:noreply, state}
    rescue
      _ in [DBConnection.ConnectionError, Postgrex.Error] ->
        Process.send_after(self(), :reload, 500)
        {:noreply, state}
    end

    def handle_info(:scan, state) do
      next = scan(state)
      # Refill freed deadline slots promptly during a synchronized burst.
      delay = if next.mode == :deadline and map_size(next.running) > 0, do: 5, else: 20
      Process.send_after(self(), :scan, delay)
      {:noreply, next}
    end

    def handle_info({:retry, id}, state),
      do: {:noreply, %{state | retry: Map.delete(state.retry, id)}}

    def handle_info({ref, result}, state) when is_reference(ref) do
      Process.demonitor(ref, [:flush])
      finished(state, ref, match?({:error, _}, result))
    end

    def handle_info({:DOWN, ref, :process, _, _}, state), do: finished(state, ref, true)

    defp outstanding? do
      Repo.cached_query!(
        "SELECT WHERE EXISTS (SELECT FROM notification_selections WHERE outcome IS NULL) OR EXISTS (SELECT FROM notification_omissions WHERE state='waiting')",
        []
      ).num_rows > 0
    end

    defp finished(state, ref, failed) do
      {{_, id}, running} = Map.pop!(state.running, ref)
      if failed, do: Process.send_after(self(), {:retry, id}, 250)
      retry = if failed, do: Map.put(state.retry, id, true), else: state.retry
      next = %{state | running: running, retry: retry}
      {:noreply, if(next.due == [], do: next, else: launch_due(next))}
    end

    defp scan(state) do
      if state.mode == :deadline do
        due = if state.due == [], do: jobs(state), else: state.due
        launch_due(%{state | due: due})
      else
        launch(state, jobs(state))
      end
    rescue
      _ in [DBConnection.ConnectionError, Postgrex.Error] -> state
    end

    # Cache only a bounded page of already due IDs. The transaction still
    # checks ownership, deadline and outcome. Restart simply scans again.
    defp launch_due(state) do
      {jobs, due} = Enum.split(state.due, state.limit - map_size(state.running))
      launch(%{state | due: due}, jobs)
    end

    defp launch(state, jobs) do
      Enum.reduce(jobs, state, fn {kind, id}, acc ->
        source = state.source

        task =
          Task.Supervisor.async_nolink(acc.tasks, fn ->
            case kind do
              :omission -> Mondek.NotificationOmission.expire(id)
              :dispatch -> NotificationDispatch.run(id, source)
              :deadline -> NotificationDispatch.release(id, "timeout", :due)
              :overflow -> NotificationDispatch.release(id, "saturated", :waiting)
              :removed -> NotificationDispatch.release(id, "removed", :removed)
            end
          end)

        put_in(acc.running[task.ref], {kind, id})
      end)
    end

    defp jobs(%{mode: :omission, running: busy, limit: limit, retry: retry}) do
      ids = Enum.map(Map.values(busy), &elem(&1, 1))

      rows =
        Repo.cached_query!(
          """
            SELECT id FROM notification_omissions WHERE state='waiting'
              AND due_at<=statement_timestamp() AND NOT (id=ANY($1::bigint[]))
            ORDER BY due_at,id LIMIT $2
          """,
          [ids ++ Map.keys(retry), limit - length(ids)]
        ).rows

      for [id] <- rows, do: {:omission, id}
    end

    defp jobs(%{mode: :deadline, running: busy, limit: limit}) when map_size(busy) == limit,
      do: []

    defp jobs(%{mode: :deadline, running: busy, retry: retry}) do
      ids = Enum.map(Map.values(busy), &elem(&1, 1))

      rows =
        Repo.cached_query!(
          """
          SELECT id FROM notification_selections WHERE outcome IS NULL
            AND deadline<=statement_timestamp() AND NOT (id=ANY($1::bigint[]))
          ORDER BY deadline,id LIMIT 40
          """,
          [ids ++ Map.keys(retry)]
        ).rows

      for [id] <- rows, do: {:deadline, id}
    end

    defp jobs(%{running: busy, limit: limit, queue: queue, source: source, retry: retry}) do
      jobs = Map.values(busy)
      ids = Enum.map(jobs, &elem(&1, 1)) ++ Map.keys(retry)
      free = limit - Enum.count(jobs, &match?({:dispatch, _}, &1))
      releases = 8 - Enum.count(jobs, fn {kind, _} -> kind != :dispatch end)

      releasing = for {kind, id} <- jobs, kind != :dispatch, do: id

      if version = NotificationDispatch.revision(source) do
        obsolete =
          Repo.cached_query!(
            """
            SELECT id FROM notification_selections WHERE outcome IS NULL AND provider_revision IS NOT NULL
              AND provider_revision IS DISTINCT FROM $1 AND NOT (id=ANY($2::bigint[]))
            ORDER BY deadline,id LIMIT $3
            """,
            [version, releasing ++ Map.keys(retry), releases]
          ).rows

        releases = releases - length(obsolete)

        rows =
          Repo.cached_query!(
            """
            SELECT id FROM notification_selections WHERE outcome IS NULL AND started_at IS NULL
              AND deadline>statement_timestamp() AND NOT (id=ANY($1::bigint[]))
            ORDER BY deadline,id LIMIT $2
            """,
            [ids, free + queue + releases]
          ).rows

        for([id] <- obsolete, do: {:removed, id}) ++
          for([id] <- Enum.take(rows, free), do: {:dispatch, id}) ++
          for [id] <- Enum.drop(rows, free + queue), do: {:overflow, id}
      else
        rows =
          Repo.cached_query!(
            """
            SELECT id FROM notification_selections WHERE outcome IS NULL
              AND NOT (id=ANY($1::bigint[]))
            ORDER BY deadline,id LIMIT $2
            """,
            [releasing ++ Map.keys(retry), releases]
          ).rows

        for [id] <- rows, do: {:removed, id}
      end
    end
  end
end
