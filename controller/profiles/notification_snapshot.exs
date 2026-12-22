# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Run in the controller directory with the local test PostgreSQL service:
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_snapshot.exs
defmodule NotificationSnapshot do
  import ExUnit.Assertions
  alias Mondek.{Monitoring, Repo}

  def verify do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = Process.whereis(Repo)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    database = "mondek_snapshot_" <> String.replace(Ecto.UUID.generate(), "-", "")
    config = Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, database)
    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, :ok, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, to: 20_261_215_160_000, log: false)
          seed()
          IO.puts("Before rebuilding the history index")
          measure()
          Ecto.Migrator.run(Repo, :up, all: true, log: false)
          IO.puts("After rebuilding the history index")
          verify_indexes()

          {:ok, _} =
            Repo.transaction(fn ->
              Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")
              IO.puts("With generic plans forced")
              verify_indexes()
            end)

          :ok
        end)
    after
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  defp verify_indexes do
    {count, backlog, history} = measure()
    assert "occurrences_unresolved_order" in count
    assert "occurrences_unresolved_order" in backlog
    assert "occurrences_terminal_order" in history
  end

  defp measure do
    {count, backlog, history} = Monitoring.notification_snapshot_queries()
    plans = {explain(:count, count), explain(:backlog, backlog), explain(:history, history)}

    # Oldest outstanding are the 100 expired failures with open owners.
    # Newest history starts with expired failures whose owners have closed.
    assert Repo.one!(count) == 300
    assert owners(backlog) == Enum.to_list(300..201//-1)
    assert owners(history) == Enum.to_list(301..400)
    plans
  end

  defp owners(query) do
    sources =
      Map.new(Repo.all(Mondek.MonitoringIncident), &{&1.id, String.to_integer(&1.source_id)})

    Enum.map(Repo.all(query), fn notice ->
      assert notice.status == "expired"
      Map.fetch!(sources, notice.monitoring_incident_id)
    end)
  end

  defp seed do
    Repo.query!("""
    INSERT INTO monitoring_incidents
      (id,scope_key,scope_kind,source_id,label,opened_at,member_count,attention_revision,status,closed_at,closure_reason)
    SELECT gen_random_uuid(),'coverage:'||i,'coverage',i::text,'Coverage',now(),1,10,
      CASE WHEN i<=300 THEN 'open' ELSE 'closed' END,
      CASE WHEN i>300 THEN now() END, CASE WHEN i>300 THEN 'monitoring_restored' END
    FROM generate_series(1,10000) i
    """)

    Repo.query!(
      """
      INSERT INTO occurrences (id,monitoring_incident_id,kind,attention_revision,payload,destination,status,inserted_at)
      SELECT gen_random_uuid(),id,'firing',revision,'{}','mailto:test@example.invalid',
        CASE WHEN revision=10 AND source_id::int<=200 THEN 'pending'
             WHEN revision=10 AND source_id::int<=500 THEN 'expired'
             WHEN revision=1 THEN 'superseded' ELSE 'delivered' END,
        now() - (10-revision)*interval '1 day' - source_id::int*interval '1 second'
      FROM monitoring_incidents CROSS JOIN generate_series(1,10) revision
      """,
      [],
      timeout: 120_000
    )

    Repo.query!("ANALYZE occurrences")
    Repo.query!("ANALYZE monitoring_incidents")
  end

  defp explain(name, query) do
    {sql, params} = Repo.to_sql(:all, query)

    results =
      for _ <- 1..5 do
        [[[plan]]] = Repo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> sql, params).rows
        plan
      end

    median = Enum.at(Enum.sort_by(results, & &1["Execution Time"]), 2)
    root = median["Plan"]
    blocks = root["Shared Hit Blocks"] + root["Shared Read Blocks"]
    names = indexes(root)

    IO.puts(
      "#{name}: median of 5 #{median["Execution Time"]} ms, #{blocks} shared blocks, #{Enum.join(names, ", ")}"
    )

    names
  end

  defp indexes(plan) do
    List.wrap(plan["Index Name"]) ++ Enum.flat_map(Map.get(plan, "Plans", []), &indexes/1)
  end
end

NotificationSnapshot.verify()
