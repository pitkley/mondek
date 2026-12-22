# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_fanout.exs
Code.require_file("notification_ingestion.exs", __DIR__)

defmodule NotificationFanoutProfile do
  import ExUnit.Assertions

  alias Mondek.{
    Correlations,
    Fixtures,
    Incident,
    NotificationActivation,
    NotificationDestinations,
    NotificationQueues,
    Repo
  }

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, _, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    send(owner, {:arrived, self(), conn.request_path, id, System.monotonic_time(:microsecond)})

    receive do
      {:release, code} -> Plug.Conn.send_resp(conn, code, "")
    after
      15000 -> raise "release timeout"
    end
  end

  def run do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = Process.whereis(Repo)
    Logger.configure(level: :warning)
    for app <- [:ecto_sql, :postgrex, :bandit], do: {:ok, _} = Application.ensure_all_started(app)
    {:ok, sink} = Bandit.start_link(plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(sink)
    database = "mondek_fanout_" <> String.replace(Ecto.UUID.generate(), "-", "")
    path = Path.join(System.tmp_dir!(), database <> ".json")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool, pool_size: 12)

    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
          Fixtures.seed_source_checks()
        end)

      Application.put_env(:mondek, :notification_adapter, :webhook)
      select(path, port, 1, 16)
      {:ok, _} = Application.ensure_all_started(:mondek)

      workloads = [
        {:idle, 1},
        {:shared, 1},
        {:isolated, 1},
        {:active, 1},
        {:draining, 1},
        {:idle, 4},
        {:shared, 4},
        {:active, 4},
        {:draining, 4},
        {:idle, 12},
        {:active, 12},
        {:idle, 24},
        {:draining, 24}
      ]

      for {{mode, count}, index} <- Enum.with_index(workloads, 1) do
        sample(mode, count, index, path, port)
      end
    after
      Application.stop(:mondek)
      File.rm(path)
      :ok = Repo.__adapter__().storage_down(config)
      Supervisor.stop(sink)
    end
  end

  defp select(path, port, revision, count) do
    ids = for i <- 1..16, do: "d" <> String.pad_leading(to_string(i), 2, "0")

    entries =
      for id <- ids,
          do: %{
            id: id,
            label: id,
            type: "webhook",
            url: "http://127.0.0.1:#{port}/#{id}",
            timeout_ms: 30000
          }

    File.write!(
      path,
      Jason.encode!(%{active: Enum.take(ids, count), destinations: entries, revision: revision})
    )

    File.chmod!(path, 0o600)
    config = NotificationDestinations.load!(path, nil, :qualification)
    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :webhook, config.webhook)
    if Process.whereis(Repo), do: :ignore = NotificationActivation.start_link([])
  end

  defp incident do
    {:ok, a} =
      Fixtures.create_source_fixture("python", "Fanout", %{
        "path" => "/",
        "warn_percent" => 80,
        "crit_percent" => 90
      })

    Fixtures.connect(%{"prepared" => %{a["id"] => 1}})
    report = Fixtures.measurement("CRIT", 1, %{"assignment_id" => a["id"]})
    assert "current" == Fixtures.disposition(Fixtures.ingest(report))
    Repo.get_by!(Incident, assignment_id: a["id"])
  end

  defp sample(mode, count, index, path, port) do
    selected =
      case mode do
        :isolated -> 3
        m when m in [:shared, :idle] -> 1
        _ -> 16
      end

    select(path, port, 2 * index, selected)

    unless mode == :idle do
      episodes = for _ <- 1..if(mode == :shared, do: 5, else: 2), do: incident()

      {:ok, preview} =
        Correlations.preview(
          %{
            "action" => "create",
            "request_id" => Ecto.UUID.generate(),
            "title" => "Load",
            "reason" => "Fanout",
            "episodes" => Enum.map(episodes, &%{"type" => "individual", "id" => &1.id})
          },
          Fixtures.at()
        )

      {:ok, _} = Correlations.apply(preview["review_token"], Fixtures.at())
    end

    if mode == :draining do
      select(path, port, 2 * index + 1, 1)
      incident()
      incident()
    end

    tasks = for _ <- 1..count, do: NotificationIngestion.start()
    ready = DateTime.utc_now()
    Process.sleep(1000)
    # Prepare a common eligibility instant for all pending real jobs.
    Repo.query!(
      "UPDATE oban_jobs SET state='scheduled',scheduled_at=now()+interval '1 hour' WHERE state='available'"
    )

    opts =
      NotificationQueues.oban_options(
        repo: Repo,
        name: FanoutWorkers,
        queues: [notifications: 4, notification_cases: 1, notification_control: 1],
        plugins: false,
        stage_interval: 100
      )

    {:ok, workers} = Oban.start_link(opts)

    try do
      Process.sleep(250)

      warm_job =
        if mode == :isolated do
          [[id]] =
            Repo.query!(
              "SELECT j.id FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE o.destination='webhook:d03' LIMIT 1"
            ).rows

          id
        end

      started = System.monotonic_time(:microsecond)
      eligible = DateTime.utc_now()

      Repo.query!(
        "UPDATE oban_jobs SET state='available',scheduled_at=now() WHERE state='scheduled' AND id IS DISTINCT FROM $1",
        [warm_job]
      )

      for {q, _} <- opts[:queues], do: Oban.Notifier.notify(FanoutWorkers, :insert, %{queue: q})

      n =
        case mode do
          :idle -> 0
          :shared -> 4
          :isolated -> 5
          :draining -> 34
          _ -> 32
        end

      arrivals = for _ <- 1..n//1, do: arrival(started)

      {arrivals, warm} =
        if mode == :isolated do
          # While both slots of d01 are busy, d02 fails and d03 succeeds.
          for {pid, r, _, _} <- arrivals,
              r != "/d01",
              do: send(pid, {:release, if(r == "/d02", do: 503, else: 204)})

          await_failures(100)
          t = System.monotonic_time(:microsecond)

          [[queue]] =
            Repo.query!(
              "UPDATE oban_jobs SET state='available',scheduled_at=now() WHERE id=$1 RETURNING queue",
              [warm_job]
            ).rows

          Oban.Notifier.notify(FanoutWorkers, :insert, %{queue: queue})
          {pid, "/d03", id, elapsed} = arrival(t)
          send(pid, {:release, 204})
          {arrivals ++ [{pid, "/d03", id, elapsed}], elapsed}
        else
          {arrivals, nil}
        end

      Process.sleep(1050)
      release = DateTime.utc_now()

      for {pid, receiver, _, _} <- arrivals,
          mode != :isolated or receiver == "/d01",
          do: send(pid, {:release, 204})

      arrivals =
        if mode == :shared do
          last = arrival(started)
          send(elem(last, 0), {:release, 204})
          arrivals ++ [last]
        else
          arrivals
        end

      assert length(Enum.uniq_by(arrivals, &elem(&1, 2))) == length(arrivals)
      Process.sleep(1400)
      stop = DateTime.utc_now()

      samples =
        Enum.flat_map(tasks, &NotificationIngestion.stop(&1).samples)
        |> Enum.filter(
          &(&1.started_at >= DateTime.to_iso8601(ready) and
              &1.started_at < DateTime.to_iso8601(stop))
        )

      n_delivered = length(arrivals) - if(mode == :isolated, do: 2, else: 0)

      assert [[^n_delivered]] =
               Repo.query!(
                 "SELECT count(*) FROM oban_jobs WHERE worker='Mondek.NotificationWorker' AND state='completed'"
               ).rows

      assert Enum.all?(samples, &is_nil(&1.error))
      timings = for {_, r, _, t} <- arrivals, do: {r, t}

      IO.puts(
        Jason.encode!(%{
          mode: mode,
          reporters: count,
          peak: n,
          ready: ready,
          warm_ms: warm,
          eligible: eligible,
          release: release,
          stop: stop,
          calls: Enum.group_by(timings, &elem(&1, 0), &elem(&1, 1)),
          phases: phases(samples, [ready, eligible, release, stop], count),
          samples: samples
        })
      )
    after
      Supervisor.stop(workers)
      Repo.query!("DELETE FROM oban_jobs")
    end
  end

  # Acquisition, SQL and commit time are measured by the calling reporter.
  # Use only the interval when every reporter was running.
  defp phases(samples, times, count) do
    Enum.zip([:before, :during, :after], Enum.chunk_every(times, 2, 1, :discard))
    |> Map.new(fn {phase, [a, b]} ->
      rows =
        Enum.filter(
          samples,
          &(&1.started_at >= DateTime.to_iso8601(a) and &1.started_at < DateTime.to_iso8601(b))
        )

      p95 = fn key ->
        values = Enum.map(rows, &Map.fetch!(&1, key)) |> Enum.sort()
        Enum.at(values, ceil(length(values) * 0.95) - 1)
      end

      {phase,
       %{
         offered_per_second: count * 10,
         achieved_per_second: length(rows) * 1_000_000 / DateTime.diff(b, a, :microsecond),
         errors: Enum.count(rows, & &1.error),
         ingestion_p95_ms: p95.(:latency_ms),
         checkout_p95_ms: p95.(:checkout_ms),
         activation_p95_ms: p95.(:activation_ms)
       }}
    end)
  end

  defp await_failures(0), do: raise("failed webhooks did not retain retries")

  defp await_failures(left) do
    case Repo.query!(
           "SELECT count(*) FROM oban_jobs j JOIN occurrences o ON j.args->>'occurrence_id'=o.id::text WHERE j.state='retryable' AND o.destination='webhook:d02' AND o.status='retrying'"
         ).rows do
      [[2]] ->
        :ok

      _ ->
        Process.sleep(20)
        await_failures(left - 1)
    end
  end

  defp arrival(started) do
    receive do
      {:arrived, pid, r, id, t} -> {pid, r, id, (t - started) / 1000}
    after
      10000 -> raise "missing webhook"
    end
  end
end

NotificationFanoutProfile.run()
