# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_comparison.exs
# Append --outage (optionally followed by 16 for full fan-out) to race a 5,000-interruption job against three real writers.
# Append --stage to race named staging and replay against real recipient denials.
# Append --stage-recovery to isolate the shared recovery size sweep.
defmodule NotificationComparisonProfile do
  @moduledoc """
  A fresh individual CRIT per sample, followed by observation and job replay.
  Manual Oban isolates SQL cost and queue age without transport or scheduler
  polling. Measure capture to worker entry on the database clock.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    Fixtures,
    Maintenance,
    MonitoringLoss,
    NotificationActivation,
    NotificationComparison,
    NotificationDestinations,
    NotificationPolicy,
    NotificationPolicyFixture,
    NotificationProjectPreview,
    NotificationQualification,
    NotificationRestrictions,
    Occurrence,
    Repo
  }

  @visible "10000000-0000-4000-8000-000000000001"
  @peer "10000000-0000-4000-8000-000000000002"
  @samples 20
  @interruptions 5_000

  def run do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    nil = Process.whereis(Repo)
    :manual = Application.fetch_env!(:mondek, Oban)[:testing]
    false = Application.fetch_env!(:mondek, :sweep_enabled)
    Logger.configure(level: :warning)
    for app <- [:ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)

    results =
      case System.argv() do
        ["--stage-recovery"] ->
          for n <- [500, 1000, 2000, 4000], do: isolated({:recovery, n})

        ["--stage"] ->
          Map.put(isolated(["--stage"]), :shared_recovery, isolated({:recovery, 4000}))

        args ->
          isolated(args)
      end

    IO.puts(Jason.encode!(results))
  end

  defp isolated(args) do
    database = "mondek_comparison_" <> String.replace(Ecto.UUID.generate(), "-", "")
    path = Path.join(System.tmp_dir!(), database <> ".json")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool)

    Application.put_env(:mondek, Repo, config)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          migrate()
          Fixtures.seed_source_checks()
        end)

      configure(path, 1)
      {:ok, _} = Application.ensure_all_started(:mondek)
      :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.query/4, self())

      results =
        case args do
          [] ->
            %{
              samples_per_count: @samples,
              results: for(count <- [1, 3, 16], do: measure(path, count))
            }

          ["--outage"] ->
            outage(path, 1, false)

          ["--outage", "16"] ->
            outage(path, 16, false)

          {:recovery, n} ->
            stage_recovery(path, n)

          ["--stage"] ->
            stage_outage(path)

          ["--acknowledged"] ->
            outage(path, 16, true)
        end

      expected = if match?({:recovery, _}, args), do: 1, else: 0
      ^expected = Repo.aggregate(Attempt, :count)
      results
    after
      :telemetry.detach(__MODULE__)
      Application.stop(:mondek)
      File.rm(path)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  # Each size uses a fresh database in the same VM. Migration modules
  # are recompiled from the same files for each of those databases.
  defp migrate do
    previous = Code.get_compiler_option(:ignore_module_conflict)
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      Ecto.Migrator.run(Repo, :up, all: true, log: false)
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
    end
  end

  defp configure(path, count) do
    ids = for i <- 1..count, do: "d" <> String.pad_leading(to_string(i), 2, "0")

    entries =
      for id <- ids, do: %{id: id, label: id, type: "webhook", url: "http://127.0.0.1:1/#{id}"}

    File.write!(path, Jason.encode!(%{revision: count, active: ids, destinations: entries}))
    File.chmod!(path, 0o600)
    config = NotificationDestinations.load!(path)
    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :webhook, config.webhook)
    ids
  end

  defp install(path, count, split \\ false) do
    NotificationPolicyFixture.reset!()
    ids = configure(path, count)
    :ignore = NotificationActivation.start_link([])
    runner = Fixtures.control()["installation_id"]

    manifest = %{
      "version" => 1,
      "defaults" => %{"crit" => "immediate"},
      "recipients" => [
        %{"id" => "ops", "destinations" => ids, "interrupting" => ids, "fallback" => hd(ids)}
      ],
      "operator" => %{"recipient" => "ops", "destination" => hd(ids)},
      "mappings" => [
        %{
          "id" => "source",
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "offline",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => [
        %{
          "id" => "page",
          "priority" => 1,
          "recipient" => "ops",
          "match" => %{"kind" => "health", "urgency" => "immediate"},
          "destinations" => ids
        }
      ]
    }

    manifest =
      if split do
        [first | rest] = ids
        [health, runner_mapping] = manifest["mappings"]

        recipients =
          for id <- ids do
            %{
              "id" => if(id == first, do: "ops", else: id),
              "destinations" => [id],
              "fallback" => id,
              "interrupting" => [id]
            }
          end

        extra =
          for id <- rest, do: %{runner_mapping | "id" => "offline-" <> id, "recipient" => id}

        put_in(
          %{
            manifest
            | "recipients" => recipients,
              "mappings" => [health, runner_mapping | extra]
          },
          ["routes", Access.at(0), "destinations"],
          [first]
        )
      else
        manifest
      end

    manifest =
      if split == :condition do
        [health | _] = manifest["mappings"]

        limited = %{
          health
          | "id" => "limited",
            "recipient" => "d02",
            "match" => Map.put(health["match"], "check_key", @visible)
        }

        manifest
        |> Map.update!("mappings", &[limited | &1])
        |> put_in(["defaults", "crit"], "routine")
        |> Map.put("routes", [])
      else
        manifest
      end

    {:ok, %{valid: true, review_token: token}} =
      NotificationProjectPreview.review(%{"manifest" => manifest})

    {:ok, 1} = NotificationPolicy.install(manifest, token, 0, "profile")
    {:ok, 0} = NotificationComparison.tick()
    {ids, manifest}
  end

  defp measure(path, count) do
    {ids, _} = install(path, count)
    sample(ids)
    samples = for _ <- 1..@samples, do: sample(ids)

    metrics =
      Map.new(Map.keys(hd(samples)), fn key ->
        values = Enum.sort(Enum.map(samples, &Map.fetch!(&1, key)))

        {key,
         %{
           min: hd(values),
           p95: Enum.at(values, ceil(@samples * 0.95) - 1),
           max: List.last(values)
         }}
      end)

    %{endpoints: count, metrics: metrics}
  end

  defp sample(ids) do
    {:ok, assignment} =
      Fixtures.create_source_fixture("python", "Comparison", %{
        "path" => "/",
        "warn_percent" => 80,
        "crit_percent" => 90
      })

    {:ok, _} = Fixtures.connect(%{"prepared" => %{assignment["id"] => 1}})
    report = Fixtures.measurement("CRIT", 1, %{"assignment_id" => assignment["id"]})
    expected_count = Repo.aggregate(Occurrence, :count) + length(ids)

    {"current", ingest} = count(fn -> Fixtures.disposition(Fixtures.ingest(report)) end)
    {{:ok, 1}, tick} = count(&NotificationComparison.tick/0)

    job =
      Repo.one!(
        from j in Oban.Job,
          where: j.worker == "Mondek.NotificationComparison",
          order_by: [desc: j.id],
          limit: 1
      )

    event = job.args["event_id"]

    [[age]] =
      Repo.query!(
        "SELECT extract(epoch FROM clock_timestamp()-dirty_at)::float8*1000 FROM notification_decision_work WHERE event_id=$1",
        [Ecto.UUID.dump!(event)]
      ).rows

    {:ok, worker} = count(fn -> NotificationComparison.perform(job) end)
    {"duplicate", duplicate} = count(fn -> Fixtures.disposition(Fixtures.ingest(report)) end)
    {:ok, replay} = count(fn -> NotificationComparison.perform(job) end)

    ^expected_count = Repo.aggregate(Occurrence, :count)
    {:ok, 0} = NotificationComparison.tick()

    %{
      legacy: legacy,
      comparison: [%{generation: 1, actions: [%{"destinations" => ^ids, "status" => "direct"}]}]
    } = NotificationComparison.report(event)

    ^ids = Enum.sort(Enum.map(legacy, & &1["destination_id"]))

    %{
      ingest_queries: ingest,
      tick_queries: tick,
      worker_queries: worker,
      duplicate_queries: duplicate,
      replay_queries: replay,
      queue_age_ms: Float.round(age, 3)
    }
  end

  # Keep the published inventory small so the contention probe measures
  # blocking by the comparison, independently of inventory review cost.
  # Only the pending gap rows are synthetic. The native loss reducer owns
  # admission, membership, message creation and event capture.
  defp seed_loss do
    {:ok, _} = Fixtures.connect()
    {:ok, _} = MonitoringLoss.reconcile(Fixtures.at())
    report = Fixtures.measurement("OK")

    Repo.query!(
      """
      WITH sample AS (SELECT * FROM monitoring_gaps ORDER BY key LIMIT 1),
           extra AS (SELECT gen_random_uuid()::text AS stream
                     FROM generate_series(1, $1 - (SELECT count(*) FROM monitoring_gaps)))
      INSERT INTO monitoring_gaps(key,identity,scope_key,details,since_at,ready_at)
      SELECT stream,gen_random_uuid(),scope_key,
             details || jsonb_build_object('key',stream,'stream_id',stream,
                         'assignment_id',stream,'source_key',stream,'coverage_id',stream),
             since_at,ready_at
      FROM extra CROSS JOIN sample
      """,
      [@interruptions]
    )

    {:ok, _} =
      Repo.transaction(fn ->
        NotificationActivation.lock!()
        Maintenance.lock!(:shared)

        MonitoringLoss.reconcile_runner!(
          Fixtures.control()["installation_id"],
          DateTime.add(Fixtures.at(), 86_400),
          report["assignment_id"]
        )
      end)

    [[@interruptions]] = Repo.query!("SELECT count(*) FROM monitoring_interruptions").rows
    {:ok, 1} = NotificationComparison.tick()
    job = Repo.one!(from j in Oban.Job, where: j.worker == "Mondek.NotificationComparison")
    {job, report}
  end

  defp stage_recovery(path, n) do
    # Link two fixture checks before ingestion. Expand the first contribution
    # only in frozen evidence, matching the reviewer's single-incident sample.
    condition = %{"namespace" => "profile", "key" => "shared", "label" => "Shared"}

    Repo.query!(
      "UPDATE configurations SET definition=jsonb_set(definition,'{outputs,0,condition}',$1::jsonb)",
      [condition]
    )

    Repo.update_all(Mondek.ResultStream, set: [condition: condition])
    install(path, 2, :condition)
    {:ok, _} = Fixtures.connect()
    shared_sample(@visible, "capacity", "WARN", 1)
    event = shared_sample(@peer, "readiness", "WARN", 1)

    [[evidence]] =
      Repo.query!("SELECT evidence FROM notification_decision_work WHERE event_id=$1", [
        Ecto.UUID.dump!(event)
      ]).rows

    [fact] = evidence["facts"]
    visible = Enum.find(fact["supporters"], &(&1["selector"]["check_key"] == @visible))
    extras = for _ <- 2..n, do: %{visible | "id" => "output:" <> Ecto.UUID.generate()}
    expected = Enum.sort(Enum.map([visible | extras], & &1["id"]))
    evidence = update_in(evidence, ["facts", Access.at(0), "supporters"], &(extras ++ &1))

    Repo.query!("UPDATE notification_decision_work SET evidence=$2 WHERE event_id=$1", [
      Ecto.UUID.dump!(event),
      evidence
    ])

    {:ok, rows} = NotificationQualification.stage(event)
    row = Enum.find(rows, &(&1.projection["recipient"] == "d02"))
    {:ok, {original, attempt, bytes}} = NotificationQualification.admit(row.id)
    ^expected = original.projection["manifest"]["supporter_ids"]
    %{"count" => ^n} = Jason.decode!(bytes)
    {:ok, :ok} = NotificationQualification.finish(attempt.id, :accepted)
    recovery = shared_sample(@visible, "capacity", "OK", 2)
    "open" = Repo.get!(Mondek.ConditionIncident, row.condition_incident_id).status

    Process.delete(:support_query)
    {rows, timings} = race_stage(recovery, "d02", "*")
    [closure] = Enum.filter(rows, &(&1.kind == "resolved"))
    "d02" = closure.projection["recipient"]
    ^expected = closure.projection["manifest"]["supporter_ids"]
    {:ok, :blocked} = NotificationQualification.admit(closure.id)
    plan = if n == 4_000, do: explain_recovery()
    Map.merge(timings, %{outputs: n, plan: plan})
  end

  defp shared_sample(id, output, health, sequence) do
    report =
      Fixtures.measurement(health, sequence, %{"assignment_id" => id})
      |> put_in(["results", Access.at(0), "key"], output)

    "current" = Fixtures.disposition(Fixtures.ingest(report))
    [[event]] = Repo.query!("SELECT event_id::text FROM notification_condition_heads").rows
    event
  end

  defp explain_recovery do
    {sql, params} = Process.delete(:support_query)

    Repo.query!("EXPLAIN (ANALYZE, TIMING OFF) " <> sql, params).rows
    |> List.flatten()
    |> Enum.filter(
      &String.contains?(&1, ["ProjectSet", "Function Scan", "Hash Join", "Execution Time"])
    )
  end

  defp stage_outage(path) do
    install(path, 1)
    {:ok, _} = Fixtures.connect()

    # Give each interruption a distinct active stream. The loss reducer
    # creates the actual gaps, memberships, legacy notices and event.
    Repo.query!(
      """
      WITH sample AS (SELECT * FROM result_streams WHERE retired_at IS NULL ORDER BY id LIMIT 1)
      INSERT INTO result_streams(id,assignment_id,result_key,label,target,environment)
      SELECT gen_random_uuid(),assignment_id,'extra-' || n,label,target,environment
      FROM sample CROSS JOIN generate_series(1, $1 - (SELECT count(*) FROM result_streams WHERE retired_at IS NULL)) n
      """,
      [@interruptions]
    )

    {:ok, _} = MonitoringLoss.reconcile(Fixtures.at())
    {:ok, _} = MonitoringLoss.reconcile(DateTime.add(Fixtures.at(), 86_400))
    [[@interruptions]] = Repo.query!("SELECT count(*) FROM monitoring_interruptions").rows

    [[event]] =
      Repo.query!("SELECT event_id::text FROM notification_decision_work WHERE kind='monitoring'").rows

    # A different runner conflicts on the same guard, but leaves all
    # 5,000 facts eligible. Revoke this runner during the replay.
    {rows, first} = race_stage(event, "ops", "runner:" <> Ecto.UUID.generate())
    @interruptions = length(rows)
    ids = MapSet.new(rows, & &1.id)
    @interruptions = MapSet.size(ids)
    @interruptions = MapSet.size(MapSet.new(rows, & &1.projection["fact"]))

    {replayed, second} = race_stage(event, "ops", "*")

    for timing <- [first, second] do
      true = timing.denial_start_ms + timing.denial_ms < timing.elapsed_ms
    end

    true = length(replayed) in 1..(@interruptions - 1)
    true = Enum.all?(replayed, &(&1.id in ids))

    @interruptions =
      Repo.aggregate(from(o in Occurrence, where: not is_nil(o.projection)), :count)

    {:ok, :blocked} = NotificationQualification.admit(hd(rows).id)

    %{interruptions: @interruptions, staging: first, replay: second}
  end

  defp race_stage(event, recipient, scope) do
    request = Ecto.UUID.generate()

    task =
      contender(fn -> NotificationRestrictions.deny(request, recipient, scope, "profile") end)

    Process.put(:stage_contender, task.pid)
    started = System.monotonic_time(:microsecond)
    {:ok, rows} = NotificationQualification.stage(event)
    finished = System.monotonic_time(:microsecond)
    {start, duration, {:ok, "pending"}} = Task.await(task)
    true = start >= started and start < finished
    %{status: "pending"} = NotificationRestrictions.fetch(request)

    {rows,
     %{
       elapsed_ms: (finished - started) / 1_000,
       rows: length(rows),
       denial_start_ms: (start - started) / 1_000,
       denial_ms: duration / 1_000
     }}
  end

  defp outage(path, count, held) do
    {_, manifest} = install(path, count, held)
    recipients = length(manifest["recipients"])
    {job, report} = seed_loss()

    if held do
      loss = Repo.one!(Mondek.MonitoringIncident)

      opts = %{
        "mode" => "until_incident_ends",
        "scope" => "episode",
        "revision" => loss.acknowledgement_revision,
        "attention_revision" => loss.attention_revision
      }

      {:ok, _} =
        MonitoringLoss.acknowledge(loss.id, opts, "Profile", DateTime.add(Fixtures.at(), 86_401))
    end

    proposal = put_in(manifest, ["defaults", "loss"], "routine")

    {:ok, %{valid: true, review_token: token}} =
      NotificationProjectPreview.review(%{"manifest" => proposal})

    request = Ecto.UUID.generate()

    contenders = %{
      ingest: contender(fn -> Fixtures.disposition(Fixtures.ingest(report)) end),
      denial: contender(fn -> NotificationRestrictions.deny(request, "ops", "*", "profile") end),
      install: contender(fn -> NotificationPolicy.install(proposal, token, 1, "profile") end)
    }

    Process.put(:contenders, contenders)
    started = System.monotonic_time(:microsecond)
    :ok = NotificationComparison.perform(job)
    finished = System.monotonic_time(:microsecond)
    Process.delete(:contenders)

    # Await every participant before checking results, including on timeout.
    results =
      Map.new(contenders, fn {name, task} -> {name, Task.await(task, 15_000)} end)

    timings =
      Map.new(results, fn {name, {start, duration, result}} ->
        true = start >= started and start < finished

        case {name, result} do
          {:ingest, "current"} -> :ok
          {:denial, {:ok, "pending"}} -> :ok
          {:install, {:ok, 2}} -> :ok
          _ -> raise "#{name} failed after #{duration / 1_000} ms with #{inspect(result)}"
        end

        {name, %{start_ms: (start - started) / 1_000, elapsed_ms: duration / 1_000}}
      end)

    %{status: "pending"} = NotificationRestrictions.fetch(request)
    event = job.args["event_id"]
    %{comparison: rows} = NotificationComparison.report(event)
    ^recipients = length(rows)
    ids = Enum.map(hd(rows).actions, & &1["fact_id"]) |> Enum.sort()
    @interruptions = length(ids)

    for row <- rows do
      ^ids = Enum.map(row.actions, & &1["fact_id"]) |> Enum.sort()

      if held do
        true = Enum.all?(row.actions, &(&1["status"] == "held"))
        ^ids = Enum.sort(for %{"reason" => "acknowledgement", "fact" => id} <- row.gates, do: id)
      end
    end

    witnesses = count * @interruptions * recipients

    [[^ids, ^witnesses]] =
      Repo.query!(
        """
        SELECT array_agg(DISTINCT f.native_id ORDER BY f.native_id),count(*) FROM notification_decision_facts l
        JOIN notification_event_facts f ON f.id=l.fact_id
        WHERE f.event_id=$1
        """,
        [Ecto.UUID.dump!(event)]
      ).rows

    [[bytes, gate_bytes]] =
      Repo.query!(
        "SELECT sum(octet_length(actions::text)),sum(octet_length(gates::text)) FROM notification_decisions WHERE event_id=$1 AND active",
        [Ecto.UUID.dump!(event)]
      ).rows

    %{
      interruptions: @interruptions,
      destinations: count,
      action_json_bytes: bytes,
      recipients: recipients,
      gate_json_bytes: gate_bytes,
      job_ms: (finished - started) / 1_000,
      decision_insert_ms: Process.get(:insert_us) / 1_000,
      contenders: timings
    }
  end

  defp contender(fun) do
    Task.async(fn ->
      receive do
        :start ->
          start = System.monotonic_time(:microsecond)
          {duration, result} = :timer.tc(fun)
          {start, duration, result}
      after
        15_000 -> raise "Worker never reached the expected lock"
      end
    end)
  end

  def query(_, times, %{query: sql} = meta, owner) when self() == owner do
    Process.put(__MODULE__, Process.get(__MODULE__, 0) + 1)

    if not String.starts_with?(sql, "EXPLAIN") and String.contains?(sql, "supporter_ids") and
         String.contains?(sql, "notification_obligations"),
       do: Process.put(:support_query, {sql, meta.params})

    # Trigger each writer once its conflicting lock has actually been acquired.
    # Never sleep or pause the worker to manufacture contention.
    if String.contains?(sql, "notification_recipient_guards") and
         String.contains?(sql, "FOR SHARE") do
      if pid = Process.delete(:stage_contender), do: send(pid, :start)
    end

    if contenders = Process.get(:contenders) do
      cond do
        String.contains?(sql, "pg_advisory_xact_lock(774015)") ->
          send(contenders.ingest.pid, :start)
          send(contenders.install.pid, :start)

        String.contains?(sql, "notification_recipient_guards") and
            String.contains?(sql, "FOR SHARE") ->
          send(contenders.denial.pid, :start)

        String.contains?(sql, "INSERT INTO notification_decisions") ->
          Process.put(
            :insert_us,
            System.convert_time_unit(times.total_time, :native, :microsecond)
          )

        true ->
          :ok
      end
    end
  end

  def query(_, _, _, _), do: :ok

  defp count(fun) do
    Process.delete(__MODULE__)
    result = fun.()
    queries = Process.delete(__MODULE__)
    true = is_integer(queries) and queries > 0
    {result, queries}
  end
end

NotificationComparisonProfile.run()
