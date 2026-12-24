# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
Code.require_file("notification_ingestion.exs", __DIR__)

defmodule NotificationBurst do
  @moduledoc """
  Pre-schema cost probe. Real ingestion, policy compilation and owner locks.
  Synthetic group, credit and receipt data. No delivery workers or network I/O.
  """
  import Ecto.Query

  alias Mondek.{
    Assignment,
    Correlations,
    Incident,
    Maintenance,
    Monitoring,
    NotificationActivation,
    NotificationEligibility,
    NotificationProject,
    NotificationProjection,
    NotificationRestrictions,
    NotificationTransactions,
    Repo
  }

  def run do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    nil = Process.whereis(Repo)
    :manual = Application.fetch_env!(:mondek, Oban)[:testing]
    false = Application.fetch_env!(:mondek, :sweep_enabled)
    true = Repo.config()[:hostname] in ["127.0.0.1", "localhost"]
    [size] = System.argv()
    true = size in ~w(100 50 25)
    for app <- [:ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(
        database: "burst_" <> String.replace(Ecto.UUID.generate(), "-", ""),
        pool: DBConnection.ConnectionPool,
        pool_size: 12
      )

    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
        end)

      {:ok, _} = Application.ensure_all_started(:mondek)
      probes = for _ <- 1..String.to_integer(size), do: NotificationIngestion.seed!()
      Enum.each(probes, &NotificationIngestion.urgent!/1)
      ids = Enum.map(probes, &elem(&1, 1)) |> Enum.sort()
      seed(probes)
      :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.query/4, self())

      try do
        check_budget!()
        projects = projects()

        runs =
          for {mode, index} <- Enum.with_index([:cold, :warm, :first, :last]) do
            result = scenario(mode, index, probes, ids, projects)
            IO.puts(Jason.encode!(result))
            result.pass
          end

        true = Enum.all?(runs)
      after
        :telemetry.detach(__MODULE__)
      end
    after
      Application.stop(:mondek)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  def query(_, _, _, pid) when pid == self(),
    do: Process.put(:queries, Process.get(:queries, 0) + 1)

  def query(_, _, _, _), do: :ok

  defp seed(probes) do
    Repo.query!("CREATE TABLE probe_projects(revision int primary key, body bytea NOT NULL)")
    Repo.query!("CREATE TABLE probe_credits(owner text primary key, spent int NOT NULL)")
    Repo.query!("CREATE TABLE probe_attempts(batch uuid, owner text, primary key(batch,owner))")
    Repo.query!("CREATE TABLE probe_batches(id uuid primary key, body bytea NOT NULL)")

    mappings =
      for {runner, id} <- probes do
        %{
          "id" => "rule-" <> id,
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner["installation_id"],
            "source_id" => id
          }
        }
      end

    hosts =
      for n <- 1..5000 do
        %{
          "environment" => "prod",
          "target_kind" => "host",
          "target_key" => Enum.at(probes, n - 1, {nil, "extra-#{n}"}) |> elem(1),
          "host" => "web-1"
        }
      end

    for rev <- [1, 2] do
      body =
        Jason.encode!(%{
          "version" => 1,
          "defaults" => %{"warn" => "routine", "crit" => "routine", "loss" => "routine"},
          "recipients" => [%{"id" => "ops", "destinations" => ["mail"], "fallback" => "mail"}],
          "operator" => %{"recipient" => "ops", "destination" => "mail"},
          "routes" => [],
          "mappings" => mappings,
          "batch_hosts" => hosts
        })

      Repo.query!("INSERT INTO probe_projects VALUES ($1,$2)", [rev, body])
    end

    Repo.query!("INSERT INTO probe_credits SELECT id,0 FROM assignments")
  end

  # Two distinct immutable revisions. Keep only this pair in the warm scenario.
  defp projects do
    false = Repo.in_transaction?()

    Repo.query!("SELECT revision,body FROM probe_projects ORDER BY revision").rows
    |> Map.new(fn [rev, bytes] ->
      {hosts, manifest} = Map.pop!(Jason.decode!(bytes), "batch_hosts")

      lookup =
        Map.new(hosts, fn h ->
          {{h["environment"], h["target_kind"], h["target_key"]}, h["host"]}
        end)

      5000 = map_size(lookup)
      {rev, {NotificationProject.compile!(manifest), lookup}}
    end)
  end

  defp now, do: System.monotonic_time(:microsecond)
  defp wait_until(us), do: Process.sleep(max(0, ceil((us - now()) / 1000)))

  defp scenario(mode, index, probes, ids, cache) do
    busy =
      case mode do
        :first -> hd(ids)
        :last -> List.last(ids)
        _ -> nil
      end

    blocker =
      if busy do
        parent = self()

        task =
          Task.async(fn ->
            Repo.transaction(fn ->
              %Assignment{} = Monitoring.lock_assignment(busy)
              send(parent, :locked)

              receive do
                :release -> :ok
              after
                20_000 -> raise "blocker timed out"
              end
            end)
          end)

        receive do
          :locked -> task
        after
          5000 -> raise "no blocker"
        end
      end

    try do
      available = Enum.reject(probes, &(elem(&1, 1) == busy))
      start = now() + 50_000
      count = if busy, do: 200, else: 400

      before = credits()

      load =
        Task.async(fn ->
          0..(count - 1)
          |> Task.async_stream(
            fn n ->
              due = start + n * 25_000
              wait_until(due)
              {runner, id} = Enum.at(available, rem(n, length(available)))
              seq = 2 + index * 1000 + n
              t = now()
              nil = NotificationIngestion.urgent!({runner, id}, seq)
              done = now()
              {done - t, done - due, done}
            end,
            max_concurrency: 8,
            timeout: 15_000
          )
          |> Enum.map(fn {:ok, s} -> s end)
        end)

      wait_until(start)

      trials =
        exercise(
          ids,
          if(mode == :cold, do: nil, else: cache),
          start + count * 25_000,
          busy,
          %{},
          []
        )

      reports = Task.await(load, 20_000)
      {good, bad} = Enum.split_with(trials, &(&1.result == :ok))
      latency = p95(for {us, _, _} <- reports, do: us)
      scheduled = p95(for {_, us, _} <- reports, do: us)
      held = p95(Enum.map(good, & &1.held))
      elapsed = Enum.max(for {_, _, t} <- reports, do: t) - start

      if busy do
        true = Enum.all?(good, &(&1.owners == List.delete(ids, busy)))
      end

      expected = List.delete(ids, busy)

      for {id, spent} <- credits() do
        true = spent == before[id] + if(id in expected, do: length(good), else: 0)
      end

      for sample <- good do
        [[bytes]] = Repo.query!("SELECT body FROM probe_batches WHERE id=$1", [sample.batch]).rows
        doc = Jason.decode!(bytes)
        true = doc["count"] == length(expected)
        true = Enum.map(doc["members"], &hd(&1["contributors"])["source_id"]) == expected

        true =
          Repo.query!("SELECT owner FROM probe_attempts WHERE batch=$1 ORDER BY owner", [
            sample.batch
          ]).rows == Enum.map(expected, &[&1])
      end

      first = if good != [], do: (List.last(good).finished - start) / 1000

      %{
        mode: mode,
        members: length(ids),
        reports: length(reports),
        offered_rps: 40,
        achieved_rps: count * 1_000_000 / max(elapsed, count * 25_000),
        revisions_recompiled_per_trial: if(mode == :cold, do: 2, else: 0),
        ingestion_p95_ms: latency,
        scheduled_p95_ms: scheduled,
        commits: length(good),
        aborts: Enum.frequencies_by(bad, & &1.result),
        first_commit_ms: first,
        hold_p95_ms: held,
        aborted_hold_p95_ms: p95(Enum.map(bad, & &1.held)),
        queries_per_commit: Enum.uniq(Enum.map(good, & &1.queries)),
        load_compile_p95_ms: p95(Enum.map(trials, & &1.load)),
        tx_p95_ms: p95(Enum.map(good, & &1.tx)),
        pass:
          length(reports) == count and latency <= 50 and scheduled <= 50 and good != [] and
            if(busy,
              do: first <= 5000 and length(good) >= 5,
              else: length(good) >= 30 and (mode != :warm or held <= 100)
            )
      }
    after
      if blocker do
        send(blocker.pid, :release)
        {:ok, :ok} = Task.await(blocker)
      end
    end
  end

  defp credits do
    Map.new(Repo.query!("SELECT owner,spent FROM probe_credits").rows, fn [owner, n] ->
      {owner, n}
    end)
  end

  defp p95([]), do: nil
  defp p95(values), do: Enum.at(Enum.sort(values), ceil(length(values) * 0.95) - 1) / 1000

  defp exercise(ids, cache, stop, busy, counts, trials) do
    if now() >= stop do
      trials
    else
      t = now()
      projects = cache || projects()
      loaded = now() - t
      Process.put(:queries, 0)
      Process.delete(:owner_start)
      start = now()
      result = freeze(ids, projects)
      finished = now()
      held = finished - Process.get(:owner_start, start)

      {status, missing, batch} =
        case result do
          {:ok, batch} -> {:ok, [], batch}
          {:error, {:busy, missing}} -> {:busy, missing, nil}
          {:error, why} when why in [:budget, :notification_lock_timeout] -> {why, [], nil}
        end

      sample = %{
        result: status,
        owners: ids,
        batch: batch,
        held: held,
        finished: finished,
        load: loaded,
        tx: finished - start,
        queries: Process.get(:queries)
      }

      trials = [sample | trials]
      counts = Enum.reduce(missing, counts, fn id, acc -> Map.update(acc, id, 1, &(&1 + 1)) end)

      # After the first split, repeatedly freeze the same surviving set so
      # reports remain under load. Never use the blocker ID to select the split.
      if status != :ok, do: Process.sleep(49 + :rand.uniform(101))

      remaining =
        if busy && not Map.has_key?(counts, :split) do
          Enum.reject(ids, &(counts[&1] == 3))
        else
          ids
        end

      counts = if remaining != ids, do: Map.put(counts, :split, true), else: counts
      exercise(remaining, cache, stop, busy, counts, trials)
    end
  end

  defp freeze(ids, projects) do
    NotificationTransactions.transaction(:routine, fn ->
      NotificationActivation.lock!()
      Maintenance.lock!(:shared)
      Correlations.lock!(:shared)
      Process.put(:owner_start, now())
      budget!()

      owners =
        Repo.all(
          from a in Assignment,
            where: a.id in ^ids,
            order_by: a.id,
            lock: "FOR UPDATE SKIP LOCKED"
        )

      missing = ids -- Enum.map(owners, & &1.id)
      if missing != [], do: Repo.rollback({:busy, missing})
      budget!()

      incidents =
        Repo.all(
          from i in Incident,
            where: i.assignment_id in ^ids and i.status == "open",
            order_by: i.assignment_id
        )

      true = Enum.map(incidents, & &1.assignment_id) == ids
      budget!()

      credits =
        Repo.query!(
          "SELECT owner FROM probe_credits WHERE owner=ANY($1) ORDER BY owner FOR UPDATE",
          [ids]
        )

      true = credits.num_rows == length(ids)
      budget!()
      NotificationRestrictions.guard!(["ops"])
      budget!()
      # No more existing rows to lock. Keep later statement timeouts
      # separate from the acquisition budget.
      Repo.query!("SET LOCAL statement_timeout = '1s'")
      denied = NotificationRestrictions.by_scope(["ops"])
      at = Monitoring.now()
      parents = Enum.zip(incidents, owners)
      windows = Maintenance.active_for_many(parents, at)

      members =
        for {i, a} <- parents do
          [] = NotificationEligibility.controls(i, windows[i.id], at)
          project(i, a, projects, denied)
        end

      body = Jason.encode!(%{kind: "burst", count: length(ids), members: members})
      true = byte_size(body) <= 262_144
      batch = Ecto.UUID.bingenerate()
      Repo.query!("INSERT INTO probe_batches VALUES ($1,$2)", [batch, body])
      Repo.query!("UPDATE probe_credits SET spent=spent+1 WHERE owner=ANY($1)", [ids])

      written =
        Repo.query!("INSERT INTO probe_attempts SELECT $1,id FROM unnest($2::text[]) AS id", [
          batch,
          ids
        ])

      true = written.num_rows == length(ids)
      batch
    end)
  rescue
    e in Postgrex.Error ->
      if e.postgres[:code] == :query_canceled,
        do: {:error, :budget},
        else: reraise(e, __STACKTRACE__)
  end

  # No individual pause exhausts the budget. The cumulative wait must
  # roll back the debit, regardless of which statement crosses the limit.
  defp check_budget! do
    before = credits()

    result =
      NotificationTransactions.transaction(:routine, fn ->
        Process.put(:owner_start, now())
        Repo.query!("UPDATE probe_credits SET spent=spent+1")

        for _ <- 1..4 do
          budget!()
          Process.sleep(18)
        end

        budget!()
      end)

    {:error, :budget} = result
    ^before = credits()
  end

  defp budget! do
    ms = div(50_000 - (now() - Process.get(:owner_start)), 1000)
    if ms < 1, do: Repo.rollback(:budget)

    Repo.query!(
      "SELECT set_config('statement_timeout',$1,true), set_config('lock_timeout',$1,true)",
      ["#{ms}ms"]
    )
  end

  defp project(i, a, projects, denied) do
    {pinned, hosts} = projects[1]
    {active, _} = projects[2]
    "web-1" = hosts[{"prod", "host", a.id}]

    selector = %{
      "kind" => "health",
      "runner_id" => a.runner_id,
      "source_id" => a.source_id,
      "check_key" => a.source_key,
      "output_key" => i.result_key
    }

    supporter = %{"id" => "output:" <> i.stream_id, "selector" => selector}
    fact = %{"id" => "observation:" <> i.opening_observation_id, "supporters" => [supporter]}

    action = %{
      "status" => "direct",
      "recipient" => "ops",
      "fact_id" => fact["id"],
      "supporter_ids" => [supporter["id"]],
      "severity" => i.health,
      "preference" => %{"urgency" => "routine"}
    }

    {:ok, doc, manifest} =
      NotificationProjection.project(%{"facts" => [fact], "purpose" => "firing"}, action)

    true = NotificationProjection.permitted?(manifest, pinned, "ops", denied)
    true = NotificationProjection.permitted?(manifest, active, "ops", denied)
    doc
  end
end

NotificationBurst.run()
