# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationMatched do
  @moduledoc "Matched staging workloads for the disposable routed profile."
  import Ecto.Query
  alias Mondek.{Assignment, Fixtures, Monitoring, NotificationScheduler, Repo}
  alias NotificationWindowsProfile, as: Windows

  # This is intentionally capture-only: each transition includes the growing
  # support set, which is much larger than a single health observation.
  def run("condition", "on", _) do
    "mondek_routed_" <> _ = Repo.config()[:database]
    declaration = %{"namespace" => "capacity", "key" => "shared", "label" => "Shared service"}
    revision = String.duplicate("b", 64)

    checks =
      for i <- 1..100 do
        key = "member-#{i}"

        %{
          "key" => key,
          "label" => key,
          "definition_revision" => revision,
          "environment" => "prod",
          "params_owner" => "source",
          "parameter_schema" => %{"fields" => %{}},
          "params" => %{},
          "interval_seconds" => 3,
          "timeout_seconds" => 2,
          "freshness_seconds" => 12,
          "outputs" => [
            %{
              "key" => "capacity",
              "label" => key,
              "target" => %{"kind" => "host", "key" => key, "label" => key},
              "condition" => declaration
            }
          ]
        }
      end

    {:ok, _} =
      Monitoring.inventory(
        Map.merge(Fixtures.control(), %{
          "runner_label" => "Condition probe",
          "source_id" => "controller-fixture-source",
          "source_revision" => revision,
          "inventory_revision" => 1,
          "complete" => true,
          "checks" => checks
        }),
        Fixtures.at()
      )

    ids = Repo.all(from a in Assignment, where: like(a.source_key, "member-%"), select: a.id)
    100 = length(ids)
    {:ok, _} = Fixtures.connect(%{"prepared" => Map.new(ids, &{&1, 1})})

    samples =
      for chunk <- Enum.chunk_every(ids, 10) do
        {us, _} = :timer.tc(fn -> upload(chunk, "CRIT") end)
        us / 1000
      end

    [[100, 100, bytes]] =
      Repo.query!("""
        SELECT count(*), max((SELECT max(jsonb_array_length(fact->'supporters'))
          FROM jsonb_array_elements(evidence->'facts') AS fact)),
          max(octet_length(evidence::text))
        FROM notification_decision_work WHERE kind='condition'
      """).rows

    %{mode: "condition", uploads_ms: samples, largest_bytes: bytes}
  end

  def run(mode, batching, workers) do
    "mondek_routed_" <> _ = Repo.config()[:database]
    true = batching in ~w(on off)
    true = mode in ~w(backlog arrival storm dual large concurrent continued warm latency)
    copies = if mode == "dual", do: 2, else: env_int("DESTINATIONS", 1, [1, 2])
    targets = Enum.take(~w(sink peer), copies)
    group_size = env_int("WINDOW_SIZE", 10, [10, 100])
    size = env_int("MESSAGES", 1000, [400, 1000])
    true = size == 1000 or mode in ~w(arrival backlog latency)
    calibration = calibrate()
    trace = mode == "latency" or System.get_env("MONDEK_RELAY_US") != nil

    {ids, pages} =
      if mode == "storm",
        do: Enum.split(Windows.seed(100), 100),
        else: Enum.split(Windows.seed(div(size, 10) + 1), size)

    hosts =
      if mode == "large",
        do: ids ++ Enum.map(1..4000, fn _ -> Ecto.UUID.generate() end),
        else: ids

    {primary, other, grants} = split(mode, ids)
    probe = if mode == "continued", do: NotificationIngestion.seed!()

    grants =
      case probe do
        nil -> grants
        {runner, source} -> runner_grants(runner["installation_id"], source)
      end

    Windows.policy(hosts, batching, targets, grants, group_size)
    if mode == "warm", do: Mondek.NotificationPolicyCache.warm!(2)
    arriving = mode in ~w(arrival concurrent)
    table = :ets.new(:waits, [:duplicate_bag, :public])
    :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &Windows.query/4, table)

    :ok =
      :telemetry.attach_many(
        {__MODULE__, :admission},
        [[:mondek, :burst, :admission], [:mondek, :notification, :immediate_retry]],
        &__MODULE__.observe/4,
        table
      )

    try do
      if trace do
        :ok =
          :telemetry.attach_many(
            {__MODULE__, :statements},
            [[:oban, :job, :start], [:oban, :job, :stop], [:mondek, :repo, :query]],
            &__MODULE__.observe/4,
            table
          )
      end

      start = now()
      if mode == "storm", do: upload(pages, "CRIT")
      if not arriving, do: upload(ids, "WARN")

      # Conservative start before the scratch schema and eligibility update.
      aligning = now()

      Windows.align(
        "live",
        if(arriving, do: 0, else: if(mode == "storm", do: 1000, else: length(ids)))
      )

      # The existing join trigger measures the later membership write.
      # For matched profiles also retain the locked selection time encoded
      # by collect_locked in the first reconciliation wake (at + 30s).
      Repo.query!(
        "ALTER TABLE notification_window_members ADD COLUMN join_written_at timestamptz"
      )

      Repo.query!("""
      CREATE FUNCTION stamp_selection() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        NEW.join_written_at := OLD.joined_at;
        NEW.joined_at := NEW.due_at - interval '30 seconds';
        IF NEW.joined_at > NEW.join_written_at OR NEW.joined_at < NEW.first_at THEN
          RAISE EXCEPTION 'inconsistent selection clock';
        END IF;
        RETURN NEW;
      END $$
      """)

      Repo.query!("""
      CREATE TRIGGER stamp_selection BEFORE UPDATE OF due_at ON notification_window_members
      FOR EACH ROW WHEN (OLD.joined_at IS NOT NULL AND OLD.join_written_at IS NULL
        AND OLD.window_id IS NOT NULL AND NEW.due_at IS NOT NULL)
      EXECUTE FUNCTION stamp_selection()
      """)

      # Fixture reports use a fixed historical clock. Only the backlog
      # exists when align/2 runs. Timestamp new eligibility at capture too.
      Repo.query!("""
        CREATE FUNCTION stamp_capture() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN NEW.inserted_at := clock_timestamp(); RETURN NEW; END $$
      """)

      Repo.query!(
        "CREATE TRIGGER stamp_capture BEFORE INSERT ON notification_events FOR EACH ROW EXECUTE FUNCTION stamp_capture()"
      )

      background = if probe, do: NotificationIngestion.start(probe)
      ready = now()

      workers.(3, fn ->
        {:ok, scheduler} = NotificationScheduler.start_link([])

        try do
          probes = submit(mode, primary, other, pages, ready)
          traffic_done = now()
          total = (length(ids) + length(pages)) * copies
          calls = collect(total, [])
          Windows.await_receipts(total, now() + 15_000_000)
          received = now()
          elapsed = (received - if(arriving, do: ready, else: aligning)) / 1000
          staging_at_receipt = stages()

          continued =
            if background, do: NotificationIngestion.stop(background) |> Map.delete(:samples)

          staging = wait_for_staging(staging_at_receipt, received + 15_000_000)
          staging_wait_ms = (now() - received) / 1000

          result =
            summarize(mode, batching, calls, ids, copies, probes, elapsed, group_size, staging)

          verify_coverage!(ids, Map.keys(probes), targets)

          Map.merge(result, %{
            staging_at_receipt: staging_at_receipt,
            staging_wait_ms: staging_wait_ms,
            calibration: calibration,
            destinations: copies,
            group_size: group_size,
            routine_messages: length(ids),
            admission: admission(table),
            alignment_ms: (ready - aligning) / 1000,
            immediate_retries: length(:ets.lookup(table, :immediate_retry)),
            preparation_ms: (ready - start) / 1000,
            submit_ms: (traffic_done - ready) / 1000,
            delivered_per_second: total * 1000 / elapsed,
            database: Windows.database(table),
            statements: statement_costs(table),
            continued: continued
          })
          |> qualify()
        after
          GenServer.stop(scheduler)
        end
      end)
    after
      :telemetry.detach({__MODULE__, :admission})
      if trace, do: :telemetry.detach({__MODULE__, :statements})
      :telemetry.detach(__MODULE__)
      :ets.delete(table)
    end
  end

  defp submit("storm", _, _, pages, ready), do: Map.new(pages, &{&1, {ready, 0}})

  defp submit(layout, primary, other, pages, _) when layout in ~w(arrival concurrent) do
    task =
      if other do
        {peers, runner} = other

        Task.async(fn ->
          for chunk <- Enum.chunk_every(peers, 32) do
            upload(chunk, "WARN", runner)
            Process.sleep(100)
          end
        end)
      end

    # Ten probes spread over the upload stream, one after each selected chunk.
    positions = if other || length(primary) < 900, do: 0..9, else: 1..28//3
    schedule = Map.new(Enum.zip(positions, pages))

    probes =
      primary
      |> Enum.chunk_every(32)
      |> Enum.with_index()
      |> Enum.flat_map(fn {chunk, i} ->
        upload(chunk, "WARN")
        Process.sleep(100)
        if page = schedule[i], do: [probe(page)], else: []
      end)

    if task, do: Task.await(task, 60_000)
    Map.new(probes)
  end

  defp submit(_, _, _, pages, _) do
    Map.new(pages, fn page ->
      Process.sleep(1000)
      probe(page)
    end)
  end

  defp summarize(mode, batching, calls, ids, copies, probes, elapsed, group_size, staging) do
    arriving = mode in ~w(arrival concurrent)
    if mode != "storm", do: 10 = map_size(probes)

    {urgent, routine} =
      Enum.split_with(calls, fn {_, _, doc, _} -> doc["urgency"] == "immediate" end)

    Windows.check_payloads(
      for({id, _, doc, _} <- routine, do: {id, doc}),
      ids,
      copies,
      group_size
    )

    Windows.check_receipts((length(ids) + map_size(probes)) * copies)
    verify_receivers!(calls)

    receive do
      {:sample, _, _, _, _} -> raise "unexpected additional receiver call"
    after
      0 -> :ok
    end

    samples = samples(urgent, probes)
    true = length(samples) == map_size(probes) * copies
    stats = Windows.metrics()

    if stats.max_staging_ms && stats.max_staging_ms > elapsed + 1000,
      do: raise("eligibility clock mismatch")

    lags = Enum.map(samples, & &1.call_ms) |> Enum.sort()
    p95 = Enum.at(lags, ceil(length(lags) * 0.95) - 1)

    direct = Enum.count(routine, fn {_, _, doc, _} -> doc["kind"] != "routine_burst" end)

    page_p95 =
      samples
      |> Enum.group_by(& &1.target, & &1.call_ms)
      |> Map.new(fn {target, times} ->
        {target, Enum.at(Enum.sort(times), ceil(length(times) * 0.95) - 1)}
      end)

    issues =
      for {reason, true} <- [
            {:pending, mode != "storm" and Enum.any?(samples, &(&1.pending == 0))},
            {:page, mode != "storm" and Enum.any?(page_p95, fn {_, ms} -> ms > 250 end)},
            {:collection,
             batching == "on" and
               (stats.missed > 0 or direct > 0 or stats.members != length(ids) * copies)},
            {:arrival, arriving and batching == "on" and stats.max_join_ms > 20_000},
            {:unfinished_staging, Enum.any?(staging, fn {_, s} -> s.jobs != s.completed end)}
          ],
          do: reason

    %{
      issues: issues,
      target_p95_ms: page_p95,
      mode: mode,
      batching: batching,
      elapsed_ms: elapsed,
      routine_calls: length(routine),
      direct: direct,
      direct_by_target: direct_by_target(routine),
      staging: staging,
      windows: stats,
      pages: length(samples),
      p95_ms: p95,
      max_ms: List.last(lags),
      samples:
        if(mode == "storm",
          do: Enum.take(Enum.sort_by(samples, & &1.call_ms, :desc), 10),
          else: samples
        )
    }
  end

  # Validate against the fixture, independent of stored routing choices.
  def verify_coverage!(ids, pages, targets, prior \\ []) do
    expected =
      for {urgency, keys} <- [{"immediate", pages}, {"routine", ids}],
          key <- keys,
          target <- targets,
          do: [urgency, key, "webhook:" <> target]

    actual =
      Repo.query!(
        """
          SELECT o.projection->'body'->>'urgency',i.assignment_id::text,o.destination
          FROM occurrences o JOIN incidents i ON i.id=o.incident_id
          JOIN correlation_credits c ON c.occurrence_id=o.id AND c.spent=1
        WHERE NOT (o.id=ANY($1::uuid[]))
        """,
        [prior]
      ).rows

    true = Enum.sort(expected) == Enum.sort(actual)
  end

  defp direct_by_target(calls) do
    calls
    |> Enum.group_by(fn {_, "/" <> target, _, _} -> target end)
    |> Map.new(fn {target, rows} ->
      times = for {_, _, doc, time} <- rows, doc["kind"] != "routine_burst", do: time
      # Exact rolling half-open one-second intervals, independent of wall clock.
      sorted = Enum.sort(times)
      total = length(sorted)

      {_, peak} =
        Enum.reduce(Enum.with_index(sorted, 1), {sorted, 0}, fn {at, n}, {left, peak} ->
          rest = Enum.drop_while(left, &(&1 <= at - 1_000_000))
          {rest, max(peak, n - (total - length(rest)))}
        end)

      {target, %{count: total, peak_second: peak}}
    end)
  end

  defp qualify(r) do
    [[late_writes, max_write_ms, missing]] =
      Repo.query!("""
        SELECT count(*) FILTER (WHERE join_written_at>=deadline),
          max(extract(epoch from join_written_at-first_at)*1000)::float8,
          count(*) FILTER (WHERE joined_at IS NOT NULL AND join_written_at IS NULL)
        FROM notification_window_members
      """).rows

    0 = missing

    [[formed, degraded, invalid]] =
      Repo.query!("""
        SELECT count(*), count(*) FILTER (WHERE degraded),
          (SELECT count(*) FROM notification_window_members
           WHERE frozen IS DISTINCT FROM (joined_at IS NOT NULL AND joined_at < deadline))
        FROM notification_windows
      """).rows

    frozen = get_in(r.admission, [:frozen, :count]) || 0
    distinct = get_in(r.admission, [:frozen, :windows]) || 0

    complete =
      formed == distinct and distinct == frozen and frozen == r.routine_calls - r.direct and
        invalid == 0 and degraded == 0 and not Map.has_key?(r.admission, :contention_release)

    delay =
      if r.calibration,
        do: r.calibration.relay.cached.median_us - r.calibration.direct.cached.median_us

    restart =
      r.mode in ~w(backlog latency) and r.batching == "on" and
        r.routine_messages == 1000 and delay in 750..1250

    {limit, ms} = if r.destinations == 1, do: {400, 75_000}, else: {1100, 105_000}

    issues =
      if restart and complete and r.direct == r.windows.missed and
           r.windows.members == r.routine_messages * r.destinations and r.direct <= limit and
           r.elapsed_ms <= ms, do: List.delete(r.issues, :collection), else: r.issues

    extra =
      for {reason, true} <- [
            {:calibration, delay != nil and delay not in 750..1250},
            {:admission, not complete},
            {:restart_drain, restart and r.elapsed_ms > ms}
          ],
          do: reason

    Map.merge(r, %{
      issues: extra ++ issues,
      added_us: delay,
      restart_gate: restart,
      late_writes: late_writes,
      max_write_ms: max_write_ms,
      formed: formed,
      degraded: degraded,
      invalid_members: invalid
    })
  end

  defp env_int(key, default, allowed) do
    value = String.to_integer(System.get_env("MONDEK_" <> key, Integer.to_string(default)))
    true = value in allowed
    value
  end

  def calibrate do
    if delay = System.get_env("MONDEK_RELAY_US") do
      %{
        requested_us: String.to_integer(delay),
        direct: probe_db(55433),
        relay: probe_db(Repo.config()[:port])
      }
    end
  end

  defp probe_db(port) do
    opts = Keyword.take(Repo.config(), [:username, :password, :database])
    {:ok, conn} = Postgrex.start_link([hostname: "127.0.0.1", port: port] ++ opts)

    try do
      for {kind, options} <- [raw: [], cached: [cache_statement: "calibration"]], into: %{} do
        run = fn -> Postgrex.query!(conn, "SELECT 1", [], options) end
        run.()
        times = for _ <- 1..101, do: elem(:timer.tc(run), 0)
        {kind, %{median_us: Enum.at(Enum.sort(times), 50)}}
      end
    after
      GenServer.stop(conn)
    end
  end

  defp admission(table) do
    :ets.lookup(table, :admission)
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
    |> Map.new(fn {outcome, keys} ->
      {outcome, %{count: length(keys), windows: length(Enum.uniq(keys))}}
    end)
  end

  def observe([:mondek, :notification, :immediate_retry], _, _, table) do
    :ets.insert(table, {:immediate_retry, 1})
  end

  def observe([:mondek, :burst, :admission], _, meta, table) do
    :ets.insert(table, {:admission, meta.outcome, meta.window})
  end

  # Instrument the isolated database-latency probe only. Aggregate by SQL
  # template, retaining no query text, bind parameters or result rows in JSON.
  def observe([:oban, :job, :start], _, %{worker: "Mondek.NotificationStagingWorker"}, _) do
    Process.put(__MODULE__, true)
  end

  def observe([:oban, :job, :stop], _, _, _), do: Process.delete(__MODULE__)

  def observe([:mondek, :repo, :query], times, meta, table) do
    if Process.get(__MODULE__) do
      us = System.convert_time_unit(times.total_time, :native, :microsecond)
      :ets.insert(table, {:statement, meta.query, us})
    end
  end

  def observe(_, _, _, _), do: :ok

  defp statement_costs(table) do
    rows = :ets.lookup(table, :statement)

    if rows != [] do
      top =
        rows
        |> Enum.group_by(&elem(&1, 1), &elem(&1, 2))
        |> Enum.map(fn {sql, times} ->
          tables =
            Regex.scan(~r/(?:FROM|UPDATE|INTO) "?([a-z_]+)/i, sql, capture: :all_but_first)
            |> List.flatten()
            |> Enum.uniq()
            |> Enum.take(3)

          %{tables: tables, calls: length(times), ms: Enum.sum(times) / 1000}
        end)
        |> Enum.sort_by(& &1.ms, :desc)
        |> Enum.take(12)

      %{count: length(rows), top: top}
    end
  end

  defp now, do: System.monotonic_time(:microsecond)

  defp split("concurrent", ids) do
    {primary, peer} = Enum.split(ids, 500)
    runner = Ecto.UUID.generate()
    opts = %{"installation_id" => runner, "prepared" => %{}}
    {:ok, _} = Fixtures.connect(opts)

    {500, _} =
      Repo.update_all(from(a in Assignment, where: a.id in ^peer), set: [runner_id: runner])

    {:ok, _} = Fixtures.connect(%{opts | "prepared" => Map.new(peer, &{&1, 1})})

    {primary, {peer, runner}, runner_grants(runner, "controller-fixture-source")}
  end

  defp split(_, ids), do: {ids, nil, []}

  defp runner_grants(runner, source) do
    health = %{
      "id" => "concurrent",
      "recipient" => "ops",
      "match" => %{
        "runner_id" => runner,
        "source_id" => source,
        "kind" => "health"
      }
    }

    loss = %{
      "id" => "concurrent-loss",
      "recipient" => "ops",
      "match" => %{"runner_id" => runner, "kind" => "runner"}
    }

    [health, loss]
  end

  defp upload(ids, health, runner \\ nil) do
    overrides = if runner, do: %{"installation_id" => runner}, else: %{}

    for chunk <- Enum.chunk_every(ids, 32) do
      reports =
        Enum.map(chunk, &Fixtures.measurement(health, 1, Map.put(overrides, "assignment_id", &1)))

      {:ok, %{"dispositions" => results}} =
        Monitoring.ingest(Fixtures.envelope(reports, overrides), Fixtures.at())

      true = Enum.all?(results, &(&1["disposition"] == "current"))
    end
  end

  defp probe(id) do
    [[pending]] =
      Repo.query!(
        "SELECT count(*) FROM oban_jobs WHERE queue='notification_staging' AND state IN ('available','executing')"
      ).rows

    upload([id], "CRIT")
    {id, {now(), pending}}
  end

  defp collect(0, calls), do: calls

  defp collect(left, calls) when left > 0 do
    receive do
      {:sample, _, _, %{"kind" => "routing_issues"}, _} ->
        raise "unmapped fixture generated a routing health warning"

      {:sample, id, path, doc, time} ->
        collect(left - length(Map.get(doc, "members", [doc])), [{id, path, doc, time} | calls])
    after
      120_000 -> raise "missing #{left} messages"
    end
  end

  def verify_receivers!(calls, prior \\ []) do
    expected =
      Repo.query!(
        """
          SELECT (CASE WHEN m.frozen THEN m.window_id ELSE o.id END)::text, o.destination
          FROM occurrences o LEFT JOIN notification_window_members m ON m.occurrence_id=o.id
        WHERE NOT (o.id=ANY($1::uuid[]))
        """,
        [prior]
      ).rows

    received =
      for {id, "/" <> target, doc, _} <- calls,
          _ <- Map.get(doc, "members", [doc]),
          do: [id, "webhook:" <> target]

    true = Enum.sort(received) == Enum.sort(expected)
  end

  defp samples(calls, probes) do
    rows =
      Repo.query!("""
        SELECT o.id::text, i.assignment_id::text, o.projection->'body',o.destination,
          extract(epoch from j.attempted_at-j.inserted_at)::float8*1000,
          extract(epoch from j.completed_at-j.attempted_at)::float8*1000,
          extract(epoch from a.started_at-j.inserted_at)::float8*1000,
          extract(epoch from a.finished_at-a.started_at)::float8*1000
        FROM occurrences o JOIN incidents i ON i.id=o.incident_id JOIN attempts a ON a.occurrence_id=o.id
        JOIN LATERAL (SELECT * FROM oban_jobs WHERE worker='Mondek.NotificationStagingWorker'
          AND args->>'event_id'=o.projection->>'event' ORDER BY id LIMIT 1) j ON true
        WHERE o.projection->'body'->>'urgency'='immediate'
      """).rows
      |> Map.new(fn [id | data] -> {id, data} end)

    first = probes |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.min()

    for {id, "/" <> target, doc, time} <- calls do
      [assignment, ^doc, "webhook:" <> ^target, wait, stage, attempt, receipt] =
        Map.fetch!(rows, id)

      {eligible, pending} = Map.fetch!(probes, assignment)

      %{
        first: eligible == first,
        call_ms: (time - eligible) / 1000,
        pending: pending,
        wait_ms: wait,
        stage_ms: stage,
        attempt_ms: attempt,
        receipt_ms: receipt,
        target: target
      }
    end
  end

  # A comparison can request another staging pass after delivery. Preserve
  # receipt timings and bound the extra observation independently.
  defp wait_for_staging(snapshot, deadline) do
    if Enum.any?(snapshot, fn {_, s} -> s.jobs != s.completed end) and now() < deadline do
      Process.sleep(100)
      wait_for_staging(stages(), deadline)
    else
      snapshot
    end
  end

  defp stages do
    Repo.query!("""
      SELECT j.queue,count(*),count(j.completed_at),sum(greatest(j.attempt-1,0))::bigint,
        max(extract(epoch FROM j.completed_at-e.inserted_at)*1000)::float8
      FROM oban_jobs j JOIN notification_events e ON e.id=(j.args->>'event_id')::uuid
      WHERE j.worker='Mondek.NotificationStagingWorker' GROUP BY j.queue
    """).rows
    |> Map.new(fn [queue, count, done, retries, last] ->
      {queue, %{jobs: count, completed: done, retries: retries, last_ms: last}}
    end)
  end
end
