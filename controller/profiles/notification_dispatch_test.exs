# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationDispatchProfile do
  use Mondek.DataCase, async: false
  alias Mondek.{ChoiceFixture, NotificationDispatch, NotificationDispatcher}

  defp additional(c, count) do
    version = NotificationDispatch.revision(c.source)

    ChoiceFixture.additional(count, fn event ->
      assert {:ok, [_]} = NotificationDispatch.stage(event, c.source, version)
    end)
  end

  defmodule Holder do
    use Oban.Worker
    @impl true
    def perform(_) do
      send(DispatchProfileOwner, {:busy, self()})

      receive do
        :done -> :ok
      after
        30000 -> :ok
      end
    end
  end

  # Sandbox auto-ownership pins a checkout to each long-lived worker.
  # Use normal production checkout semantics for this standalone profile.
  setup_all do
    original = Application.fetch_env!(:mondek, Repo)

    restart = fn config ->
      :ok = Supervisor.terminate_child(Mondek.Supervisor, Repo)
      Application.put_env(:mondek, Repo, config)
      {:ok, _} = Supervisor.restart_child(Mondek.Supervisor, Repo)
    end

    on_exit(fn ->
      restart.(original)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    end)

    restart.(Keyword.merge(original, pool: DBConnection.ConnectionPool, pool_size: 12))
    :ok
  end

  @moduletag :tmp_dir
  test "eight simultaneous omission votes fall back under quota contention", %{tmp_dir: dir} do
    c = ChoiceFixture.dispatch(dir)
    additional(c, 7)

    Repo.query!(
      "UPDATE notification_selections SET eligible=now(),deadline=now()+interval '2 seconds'"
    )

    start_supervised!({NotificationDispatcher, source: c.source})

    providers =
      for _ <- 1..8 do
        assert_receive {:request, pid, _, _}, 1500
        pid
      end

    # Hold the same quota lock on a ninth connection through all commits.
    # A worker waiting here would keep its native owner locked too.
    assert {:ok, times} =
             Repo.transaction(fn ->
               Repo.query!("SELECT pg_advisory_xact_lock(774031,hashtext($1))", [
                 Jason.encode!(["ops", "a"])
               ])

               start = System.monotonic_time(:microsecond)
               for pid <- providers, do: send(pid, {:reply, 1})
               observe_quota(start, %{})
             end)

    assert [[8]] = Repo.query!("SELECT count(*) FROM notification_choice_sends").rows
    assert [[0]] = Repo.query!("SELECT count(*) FROM notification_omissions").rows
    IO.puts("QUOTA " <> Jason.encode!(%{lag_ms: Map.values(times)}))
    assert Enum.max(Map.values(times)) <= 250
  end

  defp observe_quota(start, seen) do
    rows =
      Repo.query!(
        "SELECT id FROM notification_selections WHERE result='quota' AND outcome='fallback'"
      ).rows

    lag = (System.monotonic_time(:microsecond) - start) / 1000
    assert lag < 3000
    seen = Enum.reduce(rows, seen, fn [id], acc -> Map.put_new(acc, id, lag) end)

    if map_size(seen) == 8 do
      seen
    else
      Process.sleep(2)
      observe_quota(start, seen)
    end
  end

  for wave <- 1..String.to_integer(System.get_env("MONDEK_DISPATCH_WAVES", "1")) do
    @tag wave: wave
    test "saturated staging wave #{wave}", %{tmp_dir: dir, wave: n} do
      Process.register(self(), DispatchProfileOwner)

      start_supervised!(
        {Oban,
         name: DispatchProfileQueues,
         repo: Repo,
         queues: [notification_staging: 2, notification_staging_immediate: 1],
         plugins: false}
      )

      holders =
        for queue <- [
              :notification_staging,
              :notification_staging,
              :notification_staging_immediate
            ] do
          Oban.insert!(DispatchProfileQueues, Holder.new(%{}, queue: queue))
          assert_receive {:busy, pid}, 3000
          pid
        end

      c = ChoiceFixture.dispatch(dir)
      additional(c, 49)
      # Align all synthetic eligibility times before starting the supervisor.
      anchor = System.monotonic_time(:microsecond)

      [[remaining]] =
        Repo.query!("""
        WITH start AS MATERIALIZED (SELECT clock_timestamp() AS t),
        aligned AS (UPDATE notification_selections SET eligible=t,deadline=t+interval '2 seconds'
          FROM start RETURNING deadline)
        SELECT extract(epoch FROM (min(deadline)-clock_timestamp()))::float8 FROM aligned
        """).rows

      deadline = anchor + round(remaining * 1_000_000)
      start_supervised!({NotificationDispatcher, source: c.source})

      providers =
        for _ <- 1..8 do
          assert_receive {:request, pid, _, _}, 1500
          pid
        end

      Process.sleep(200)

      assert [[8, 32, 10]] =
               Repo.query!("""
               SELECT count(started_at),count(*) FILTER(WHERE outcome IS NULL AND started_at IS NULL),
                 count(*) FILTER(WHERE result='saturated') FROM notification_selections
               """).rows

      assert System.monotonic_time(:microsecond) < deadline
      Process.sleep(max(0, div(deadline - System.monotonic_time(:microsecond), 1000) - 10))
      times = observe(deadline, %{})

      assert %{running: [_, _]} =
               Oban.check_queue(DispatchProfileQueues, queue: :notification_staging)

      assert %{running: [_]} =
               Oban.check_queue(DispatchProfileQueues, queue: :notification_staging_immediate)

      assert [[50, 50]] =
               Repo.query!(
                 "SELECT count(*),count(DISTINCT scope_id) FROM notification_choice_sends"
               ).rows

      for pid <- providers, do: send(pid, :invalid)
      refute_receive {:request, _, _, _}, 100
      stop_supervised!(NotificationDispatcher)
      for pid <- holders, do: send(pid, :done)
      stop_supervised!(DispatchProfileQueues)
      values = Enum.group_by(Map.values(times), &elem(&1, 0), &elem(&1, 1))
      IO.puts("DISPATCH " <> Jason.encode!(%{wave: n, lag_ms: values}))
      assert length(values.started) == 8 and length(values.queued) == 32

      for samples <- Map.values(values) do
        assert Enum.max(samples) <= 500
        assert Enum.at(Enum.sort(samples), ceil(0.95 * length(samples)) - 1) <= 250
      end
    end
  end

  defp observe(deadline, seen) do
    rows =
      Repo.query!(
        "SELECT id,started_at IS NOT NULL FROM notification_selections WHERE outcome='fallback' AND result<>'saturated'"
      ).rows

    lag = (System.monotonic_time(:microsecond) - deadline) / 1000
    assert lag < 3000

    seen =
      Enum.reduce(rows, seen, fn [id, started], map ->
        Map.put_new(map, id, {if(started, do: :started, else: :queued), lag})
      end)

    if map_size(seen) == 40 do
      seen
    else
      Process.sleep(2)
      observe(deadline, seen)
    end
  end
end
