# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationWindowPlans do
  @moduledoc "Replay production queries against indexed temporary tables in the disposable profile."
  alias Mondek.{NotificationBurst, NotificationCaseProbe, NotificationCollection, Repo}
  alias NotificationWindowsProfile, as: Windows

  @tables ~w(occurrences attempts notification_windows notification_window_members oban_jobs
             correlation_cases correlation_memberships notification_bursts notification_claims)

  def run do
    "mondek_routed_" <> _ = Repo.config()[:database]
    ids = Windows.seed(1)
    Windows.policy(ids, "on")
    Windows.ingest(ids)
    queries = :ets.new(:queries, [:public])
    :ok = :telemetry.attach(__MODULE__, [:mondek, :repo, :query], &__MODULE__.capture/4, queries)

    try do
      Windows.stage(ids)
      {:ok, result} = Repo.transaction(fn -> measure(queries) end, timeout: 180_000)
      result
    after
      :telemetry.detach(__MODULE__)
      :ets.delete(queries)
    end
  end

  defp measure(queries) do
    for table <- @tables do
      Repo.query!(
        "CREATE TEMP TABLE #{table} (LIKE public.#{table} INCLUDING ALL) ON COMMIT DROP"
      )

      Repo.query!("INSERT INTO #{table} SELECT * FROM public.#{table}")
    end

    key = settlement_fixture()
    history()
    for table <- @tables, do: Repo.query!("ANALYZE #{table}")

    # Roll back enqueue and settlement writes before replaying their plans.
    Repo.query!("SAVEPOINT capture")
    :ok = NotificationCollection.tick()
    {:ok, :done} = NotificationBurst.settle(key)
    Repo.query!("ROLLBACK TO capture")

    result = %{
      due: explain(queries, :due, 50),
      repair: explain(queries, :repair, 10),
      history: explain(queries, :history, 0),
      reuse: reuse(queries),
      settlement: explain(queries, :settlement, 10),
      owners: explain(queries, :owners, 10)
    }

    Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")

    generic =
      for kind <- [:history, :reuse, :owners, :settlement], into: %{} do
        {kind, explain(queries, kind, result[kind].rows, true)}
      end

    Repo.query!("SET LOCAL plan_cache_mode = DEFAULT")

    cases =
      for {label, size} <- [
            ten: 10,
            thousand: 1000,
            incompatible: 100,
            incompatible_thousand: 1000
          ],
          into: %{} do
        incompatible = label in [:incompatible, :incompatible_thousand]
        cases(size, incompatible)
        expected = min(50, div(1000, size))
        Repo.query!("SET LOCAL statement_timeout = '100ms'")
        params = [nil, false, 50]
        :ets.insert(queries, {:case_page, NotificationCaseProbe.page_sql(), params})
        page = explain(queries, :case_page, expected)
        ids = Repo.query!(NotificationCaseProbe.page_sql(), params).rows |> Enum.map(&hd/1)
        :ets.insert(queries, {:case_probe, NotificationCaseProbe.groups_sql(), [ids, nil, nil]})
        groups = explain(queries, :case_probe, if(incompatible, do: 0, else: expected))
        Repo.query!("SET LOCAL statement_timeout = DEFAULT")
        {label, %{page: page, groups: groups, ms: page.ms + groups.ms}}
      end

    issues = for {k, v} <- cases, v.ms >= 100, do: k
    Map.merge(result, %{cases: cases, over_limit: issues, generic: generic})
  end

  defp reuse(queries) do
    [{:history, sql, _}] = :ets.lookup(queries, :history)
    [[incident]] = Repo.query!("SELECT incident FROM fixture WHERE n=1").rows
    :ets.insert(queries, {:reuse, sql, [incident, "ops", "sink"]})
    explain(queries, :reuse, 1)
  end

  defp settlement_fixture do
    Repo.query!(
      "INSERT INTO oban_jobs(id,worker,state) VALUES (-300000,'Mondek.NotificationBurstWorker','executing')"
    )

    [[key]] =
      Repo.query!("""
      INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,closer_job,queued_generation)
      SELECT gen_random_uuid(),partition_key,definition,now(),'sealed',-300000,1 FROM notification_window_members LIMIT 1 RETURNING id
      """).rows

    10 =
      Repo.query!(
        "UPDATE notification_window_members SET window_id=$1,state='waiting',frozen=true,due_at=NULL",
        [key]
      ).num_rows

    Repo.query!("UPDATE occurrences SET status='delivering'")

    Repo.query!(
      "UPDATE oban_jobs SET state='scheduled' WHERE id IN (SELECT job_id FROM notification_window_members)"
    )

    Repo.query!(
      "INSERT INTO attempts(id,occurrence_id,status,started_at) SELECT gen_random_uuid(),id,'started',now() FROM occurrences"
    )

    Repo.query!(
      """
      INSERT INTO notification_claims(obligation_id,occurrence_id,version,epoch,token,kind,claimant)
      SELECT o.obligation_id,o.id,1,1,a.id,'burst',$1 FROM occurrences o JOIN attempts a ON a.occurrence_id=o.id
      """,
      [key]
    )

    Repo.query!("""
    INSERT INTO notification_bursts(id,generation,attempt_id,job_id,body,digest,admitted_at,receipt)
    SELECT id,1,gen_random_uuid(),closer_job,'{}','{}',now(),'accepted' FROM notification_windows
    """)

    key
  end

  defp history do
    Repo.query!("""
    CREATE TEMP TABLE fixture ON COMMIT DROP AS
      SELECT n, gen_random_uuid() AS occurrence, gen_random_uuid() AS obligation,
        gen_random_uuid() AS incident, gen_random_uuid() AS win, -n AS job,
        convert_to(n::text,'UTF8') AS partition, n>1000 AS settled
      FROM generate_series(1,101000) n
    """)

    Repo.query!("""
    INSERT INTO oban_jobs(id,worker,state,args,completed_at)
      SELECT job,'Mondek.RoutedNotificationWorker',
        (CASE WHEN settled THEN 'completed' ELSE 'scheduled' END)::oban_job_state,
        jsonb_build_object('occurrence_id',occurrence),CASE WHEN settled THEN now() END FROM fixture
    """)

    Repo.query!(
      """
      INSERT INTO occurrences(id,incident_id,obligation_id,inserted_at,destination,payload,attention_revision,kind,status,delivered_at,collection_dirty,projection)
        SELECT occurrence,incident,obligation,now(),'webhook:sink',jsonb_build_object('occurrence_id',occurrence),1,'firing',
          CASE WHEN settled THEN 'delivered' ELSE 'pending' END,CASE WHEN settled THEN now() END,n BETWEEN 501 AND 600,
          '{"recipient":"ops","endpoint":"sink","purpose":"failure","revision":2,"exact_case_eligible":true,"protected":false,"delivery_class":"routine"}'
        FROM fixture
      """,
      [],
      timeout: 60_000
    )

    Repo.query!("""
    INSERT INTO attempts(id,occurrence_id,status,started_at,finished_at)
      SELECT gen_random_uuid(),occurrence,'accepted',now(),now() FROM fixture WHERE settled
    """)

    Repo.query!("""
    INSERT INTO notification_windows(id,partition_key,definition,closes_at,state,repair_done,closer_job,queued_generation)
      SELECT win,partition,'{}',now(),CASE WHEN n<=990 THEN 'open' ELSE 'sealed' END,settled,
        CASE WHEN n>990 THEN job-101000 END,1 FROM fixture
    """)

    Repo.query!("""
    INSERT INTO oban_jobs(id,worker,state,args,completed_at)
      SELECT job-101000,'Mondek.NotificationBurstWorker','completed',jsonb_build_object('burst_id',win),now()
      FROM fixture WHERE n>990
    """)

    Repo.query!("""
    INSERT INTO notification_bursts(id,generation,attempt_id,job_id,body,digest,admitted_at,receipt,settled_at)
      SELECT win,1,gen_random_uuid(),job-101000,'{}','{}',now(),'accepted',now() FROM fixture WHERE settled
    """)

    Repo.query!("""
    INSERT INTO notification_window_members(occurrence_id,obligation_id,incident_id,recipient,endpoint,
        attention_revision,version,epoch,partition_key,definition,job_id,window_id,first_at,deadline,due_at,estimated_bytes,state,frozen)
      SELECT occurrence,obligation,incident,'ops','sink',1,1,1,partition,'{"transport":"same"}',job,win,now(),now(),
        CASE WHEN n<=500 THEN now() WHEN NOT settled THEN now()+interval '1 hour' END,500,
        CASE WHEN settled THEN 'ended' ELSE 'waiting' END,settled FROM fixture
    """)
  end

  defp cases(size, incompatible) do
    Repo.query!("TRUNCATE correlation_memberships, correlation_cases")
    # Keep every settled case ahead of the live page. Their memberships
    # still exist, so the query must find work from active windows.
    Repo.query!("""
    INSERT INTO correlation_cases(id,title,inserted_at,batching_enabled,terminal_at)
    SELECT lpad(to_hex(i),32,'0')::uuid,'Settled',now(),true,now()
    FROM generate_series(1,10000) i
    """)

    Repo.query!("""
    INSERT INTO correlation_memberships(id,incident_id,case_id,inserted_at)
    SELECT gen_random_uuid(),incident,lpad(to_hex((n-991)/10),32,'0')::uuid,now()
    FROM fixture WHERE settled
    """)

    Repo.query!(
      """
      INSERT INTO correlation_cases(id,title,inserted_at,batching_enabled)
        SELECT md5(n::text)::uuid,'Case',now(),true FROM generate_series(0,$1::integer-1) n
      """,
      [div(1000, size)]
    )

    Repo.query!(
      """
      INSERT INTO correlation_memberships(id,incident_id,case_id,inserted_at)
        SELECT gen_random_uuid(),incident,md5(((n-1)/$1::int)::text)::uuid,now() FROM fixture WHERE NOT settled
      """,
      [size]
    )

    if incompatible do
      Repo.query!(
        "UPDATE occurrences SET payload=payload || jsonb_build_object('variant',id) WHERE status='pending'"
      )

      Repo.query!(
        "UPDATE notification_window_members SET definition=jsonb_build_object('transport',occurrence_id) WHERE due_at IS NOT NULL"
      )

      Repo.query!("ANALYZE occurrences")
      Repo.query!("ANALYZE notification_window_members")
    end

    Repo.query!("ANALYZE correlation_cases")
    Repo.query!("ANALYZE correlation_memberships")
  end

  defp explain(queries, kind, expected), do: explain(queries, kind, expected, false)

  defp explain(queries, kind, expected, generic) do
    [{^kind, sql, params}] = :ets.lookup(queries, kind)

    {sql, params} =
      if generic do
        # PREPARE the same production statement. EXPLAIN alone plans with
        # the supplied values even when plan_cache_mode forces generic plans.
        Repo.query!("PREPARE history_probe AS " <> sql)

        format =
          case kind do
            k when k in [:history, :reuse] ->
              "SELECT format('EXECUTE history_probe(%L,%L,%L)', $1::uuid,$2::text,$3::text)"

            :owners ->
              "SELECT format('EXECUTE history_probe(%L)', $1::uuid)"

            :settlement ->
              "SELECT format('EXECUTE history_probe(%L,%L)', $1::uuid,$2::boolean)"
          end

        [[execute]] = Repo.query!(format, params).rows
        {execute, []}
      else
        {sql, params}
      end

    Repo.query!("SAVEPOINT plan")

    [[[%{"Plan" => root, "Execution Time" => ms} = plan]]] =
      Repo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> sql, params, timeout: 30_000).rows

    if kind == :settlement do
      [[10]] =
        Repo.query!(
          "SELECT count(*) FROM notification_window_members m JOIN oban_jobs j ON j.id=m.job_id WHERE m.frozen AND m.state='waiting' AND j.state='completed'"
        ).rows
    end

    Repo.query!("ROLLBACK TO plan")

    if generic do
      [[1]] =
        Repo.query!("SELECT generic_plans FROM pg_prepared_statements WHERE name='history_probe'").rows

      Repo.query!("DEALLOCATE history_probe")
    end

    IO.puts(Jason.encode!(%{query: kind, generic: generic, plan: plan}))
    true = expected == if(kind == :settlement, do: hd(root["Plans"]), else: root)["Actual Rows"]
    nodes = flatten(root)
    verify!(kind, nodes)

    %{
      ms: ms,
      rows: expected,
      indexes: Enum.uniq(for %{"Index Name" => i, "Actual Loops" => n} <- nodes, n > 0, do: i)
    }
  end

  # Assert actual work independently of the LIMIT on the final result.
  defp verify!(:due, nodes) do
    [%{"Plans" => arms}] = Enum.filter(nodes, &(&1["Node Type"] == "Append"))
    true = Enum.map(arms, &(&1["Actual Rows"] * &1["Actual Loops"])) == [500, 100, 100]
    executed!(nodes, ~w(o m notification_windows notification_window_members))
  end

  defp verify!(:repair, nodes), do: executed!(nodes, ~w(w j))
  defp verify!(:settlement, nodes), do: executed!(nodes, ~w(b j notification_window_members))
  defp verify!(:owners, nodes), do: executed!(nodes, ~w(i m))
  defp verify!(:history, nodes), do: executed!(nodes, ~w(m o a))
  defp verify!(:reuse, nodes), do: executed!(nodes, ~w(m))
  defp verify!(:case_page, nodes), do: executed!(nodes, ~w(m cm c))
  defp verify!(:case_probe, nodes), do: executed!(nodes, ~w(m cm c o))

  defp executed!(nodes, aliases) do
    for name <- aliases do
      unless Enum.any?(
               nodes,
               &(&1["Alias"] == name and &1["Actual Loops"] > 0 and
                   &1["Node Type"] != "ModifyTable")
             ),
             do: raise("unexecuted relation #{name}")
    end
  end

  defp flatten(node), do: [node | Enum.flat_map(Map.get(node, "Plans", []), &flatten/1)]

  def capture(_, _, %{query: sql, params: params}, table) do
    kind =
      cond do
        String.starts_with?(sql, "EXPLAIN") ->
          nil

        String.contains?(sql, "SELECT DISTINCT partition_key FROM") ->
          :due

        String.contains?(sql, "SELECT w.id,w.generation FROM notification_windows w") and
            String.contains?(sql, "NOT w.repair_done") ->
          :repair

        String.contains?(sql, "SELECT m.first_at,m.deadline,m.state") ->
          :history

        String.contains?(sql, "UPDATE oban_jobs j SET") and String.contains?(sql, "b.fallback_at") ->
          :settlement

        String.contains?(
          sql,
          "SELECT DISTINCT i.assignment_id FROM incidents i JOIN notification_window_members"
        ) ->
          :owners

        true ->
          nil
      end

    if kind, do: :ets.insert(table, {kind, sql, params})
  end
end
