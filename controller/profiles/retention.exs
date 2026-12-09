# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Explicit, destructive test-database profile outside normal test discovery.

unless Mix.env() == :test and Mondek.Repo.config()[:database] == "mondek_test" and
         Mondek.Repo.config()[:hostname] == "127.0.0.1" and
         Mondek.Repo.config()[:port] == 55433 do
  raise "Retention profile requires an isolated mondek_test database on 127.0.0.1:55433"
end

defmodule Mondek.RetentionProfile do
  use Mondek.DataCase, async: false

  @tag timeout: 300_000
  test "drain mixed age and count backlogs while runner HTTP traffic continues" do
    count = System.get_env("MONDEK_RETENTION_PROFILE_ROWS", "105000") |> String.to_integer()
    assert count in [105_000, 400_000]
    protected = div(count, 100)
    aged = div(count, 200)
    cap = Mondek.Retention.policy().max_observations
    assert count - protected - aged >= cap

    pid = start_supervised!({Bandit, plug: MondekWeb.Endpoint, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    url = "http://127.0.0.1:#{port}/api/v1/runner"

    post!(url, "/control", control())
    opening = current_report(1)

    assert %{"dispositions" => [%{"disposition" => "current"}]} =
             post!(url, "/observations", envelope([opening]))

    now = Monitoring.now()
    assignment = Repo.get!(Assignment, opening["assignment_id"])
    seed!(opening, protected, aged, count, now)

    Repo.insert_all(Mondek.SourceInventory, [
      %{
        runner_id: opening["installation_id"],
        source_id: assignment.source_id,
        revision: 1,
        source_revision: String.duplicate("a", 64),
        payload: %{},
        received_at: now
      }
    ])

    Repo.query!("VACUUM (ANALYZE) observations")
    Repo.query!("ANALYZE")

    state =
      Map.merge(Map.take(opening, ~w(installation_id session_id assignment_id generation)), %{
        "version" => 1,
        "boot" => 1,
        "operation" => "get",
        "scope" => "source",
        "source_id" => assignment.source_id,
        "key" => "retention-profile"
      })

    traffic = [
      start_traffic(fn _ -> post!(url, "/control", control()) end),
      start_traffic(fn _ -> assert %{"status" => "missing"} = post!(url, "/state", state) end),
      start_traffic(fn sequence ->
        assert %{"dispositions" => [%{"disposition" => "current"}]} =
                 post!(url, "/observations", envelope([current_report(sequence)]))
      end)
    ]

    for %{pid: pid} <- traffic do
      assert_receive {:traffic_started, ^pid}, 5_000
    end

    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:mondek, :repo, :query], &__MODULE__.track_query/4, self())

    {passes, elapsed, timing, plans} =
      try do
        drain(now, 0, 0, %{}, [])
      after
        Enum.each(traffic, &send(&1.pid, :stop))
        :telemetry.detach(handler)
      end

    request_summary =
      ["control", "state", "observations"]
      |> Enum.zip(Task.await_many(traffic, 5_000))
      |> Map.new()

    assert Repo.get!(Observation, opening["id"]).payload == opening

    protected_end = 1_000_000 + protected
    aged_end = protected_end + aged

    assert Repo.aggregate(
             from(o in Observation,
               where: o.sequence > 1_000_000 and o.sequence <= ^protected_end
             ),
             :count
           ) == protected

    refute Repo.exists?(
             from o in Observation, where: o.sequence > ^protected_end and o.sequence <= ^aged_end
           )

    remaining = Repo.aggregate(Observation, :count)
    assert remaining <= cap + protected + length(traffic)
    assert passes.deleted > request_summary["observations"].requests

    IO.puts(
      "RETENTION_PROFILE " <>
        Jason.encode!(%{
          synthetic_receipts: count,
          protected_aged: protected,
          eligible_aged: aged,
          count_cap: cap,
          passes: passes.count,
          deleted_receipts: passes.deleted,
          final_receipts: remaining,
          sweep_ms: elapsed / 1000,
          max_pass_ms: Enum.max(timing) / 1000,
          query_plans: plans,
          traffic: request_summary
        })
    )
  end

  defp seed!(opening, protected, aged, count, now) do
    Repo.query!(
      """
      INSERT INTO observations (id,assignment_id,installation_id,session_id,generation,sequence,
        started_at,evaluated_at,received_at,payload,disposition)
      SELECT md5('retention-profile-' || n)::uuid,assignment_id,installation_id,session_id,generation,
        1000000+n,started_at,evaluated_at,
        CASE WHEN n <= $2 THEN $4::timestamp - interval '10 days'
             WHEN n <= $2+$3 THEN $4::timestamp - interval '9 days'
             ELSE $4::timestamp - interval '2 days' + (n / 5000) * interval '1 minute' END,payload,'historical'
      FROM observations CROSS JOIN generate_series(1,$5::integer) n WHERE id=$1
      """,
      [Ecto.UUID.dump!(opening["id"]), protected, aged, now, count],
      timeout: 60_000
    )

    # Closure snapshots cover every receipt in the oldest uninterrupted run.
    # Grouping by 50 keeps each snapshot within its real schema bounds.
    Repo.query!(
      """
      INSERT INTO monitoring_incidents (id,scope_kind,source_id,scope_key,label,status,
        opened_at,closed_at,closure_reason,member_count,member_snapshot,closing_evidence)
      SELECT gen_random_uuid(),'coverage','retention-profile','coverage:retention-profile',
        'Synthetic retention evidence','closed',$1,$1,'monitoring_restored',count(*),
        ARRAY[]::jsonb[],array_agg(jsonb_build_object('observation_id',id::text))
      FROM observations WHERE sequence BETWEEN 1000001 AND 1000000+$2
      GROUP BY (sequence-1000001)/50
      """,
      [now, protected]
    )

    Repo.query!(
      """
      INSERT INTO occurrences (id,monitoring_incident_id,kind,attention_revision,payload,
        destination,status,inserted_at)
      SELECT gen_random_uuid(),id,'resolved',1,
        jsonb_build_object('closing_evidence',to_jsonb(closing_evidence)),
        'http://target:8080/webhook','delivered',$1
      FROM monitoring_incidents
      """,
      [now]
    )

    Repo.query!(
      """
      INSERT INTO incidents (id,assignment_id,health,status,opened_at,closed_at,opening_generation,attention_revision,
        opening_observation_id,latest_failure_observation_id)
      SELECT gen_random_uuid(),assignment_id,'CRIT','closed',$1,$1,1,1,id,id
      FROM observations WHERE sequence BETWEEN 1000001 AND 1000000+$2
      """,
      [now, protected]
    )
  end

  defp drain(now, pass, deleted, plans, timings) do
    assert pass < 450, "Eligible backlog failed to drain"
    Process.put(:retention_profile_queries, [])
    {us, outcome} = :timer.tc(fn -> Mondek.Sweeper.sweep(now) end)

    assert match?({:ok, _}, outcome),
           "Retention pass #{pass + 1} failed in #{div(us, 1000)} ms: #{inspect(outcome)}"

    {:ok, result} = outcome
    queries = Process.get(:retention_profile_queries)

    plans =
      Enum.reduce(queries, plans, fn {kind, query, params, query_us}, plans ->
        Map.put_new_lazy(plans, kind, fn ->
          if System.get_env("MONDEK_RETENTION_PROFILE_PLAN") == "1" do
            %{
              first_query_ms: query_us / 1000,
              optimized: explain(query, params),
              legacy: legacy_plan(kind, params)
            }
          else
            %{first_query_ms: query_us / 1000}
          end
        end)
      end)

    timings = [us | timings]
    deleted = deleted + result.deleted.observations

    if result.more? do
      drain(now, pass + 1, deleted, plans, timings)
    else
      {%{count: pass + 1, deleted: deleted}, Enum.sum(timings), timings, plans}
    end
  end

  def track_query(_event, measurements, metadata, owner) do
    with true <- self() == owner,
         ["/*", "retention", kind, "candidates", _] <- String.split(metadata.query, " ", parts: 5) do
      us = System.convert_time_unit(measurements.query_time, :native, :microsecond)

      Process.put(:retention_profile_queries, [
        {kind, metadata.query, metadata.params, us} | Process.get(:retention_profile_queries, [])
      ])
    end
  end

  defp legacy_plan(kind, [history_cutoff, boundary, limit]) do
    if dir = System.get_env("MONDEK_RETENTION_PROFILE_LEGACY_DIR") do
      params =
        case kind do
          "age" -> [boundary, history_cutoff, limit]
          "count" -> [history_cutoff, limit, boundary]
        end

      explain(File.read!(Path.join(dir, kind <> ".sql")), params)
    end
  end

  defp explain(query, params) do
    try do
      {:ok, summary} =
        Repo.transaction(
          fn ->
            Repo.query!("SET LOCAL statement_timeout = '12s'")

            %{rows: [[[plan]]]} =
              Repo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> query, params)

            %{
              ms: plan["Execution Time"],
              nodes: nodes(plan["Plan"]),
              shared_blocks:
                plan["Plan"]["Shared Hit Blocks"] + plan["Plan"]["Shared Read Blocks"]
            }
          end,
          timeout: 15_000
        )

      summary
    rescue
      error in Postgrex.Error ->
        if error.postgres.code == :query_canceled,
          do: %{timeout_ms: 12_000},
          else: reraise(error, __STACKTRACE__)
    end
  end

  defp nodes(plan) do
    node = Enum.reject([plan["Node Type"], plan["Index Name"]], &is_nil/1) |> Enum.join(" / ")
    Enum.uniq([node | Enum.flat_map(Map.get(plan, "Plans", []), &nodes/1)])
  end

  defp current_report(sequence) do
    time = DateTime.to_iso8601(Monitoring.now())

    measurement("CRIT", sequence, %{"started_at" => time, "evaluated_at" => time})
    |> put_in(["results", Access.at(0), "source_at"], time)
  end

  defp start_traffic(request) do
    parent = self()

    Task.async(fn ->
      {us, _} = :timer.tc(fn -> request.(2) end)
      send(parent, {:traffic_started, self()})
      traffic(request, 3, 1, us)
    end)
  end

  defp traffic(request, sequence, count, max_us) do
    receive do
      :stop -> %{requests: count, max_ms: max_us / 1000}
    after
      100 ->
        {us, _} = :timer.tc(fn -> request.(sequence) end)
        traffic(request, sequence + 1, count + 1, max(max_us, us))
    end
  end

  defp post!(url, path, body) do
    {:ok, {{_, 200, _}, _, json}} =
      :httpc.request(
        :post,
        {String.to_charlist(url <> path), [], ~c"application/json", Jason.encode!(body)},
        [timeout: 5_000],
        body_format: :binary
      )

    json |> Jason.decode!() |> Mondek.APIResponse.unpack()
  end
end
