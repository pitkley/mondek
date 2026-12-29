# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# MIX_ENV=test PGPORT=55441 mix run --no-start profiles/notification_upgrade_performance.exs
Code.require_file("notification_upgrade_history.exs", __DIR__)

defmodule NotificationUpgradePerformance do
  @moduledoc "Time release migrations over synthetic, stopped 0.0.19 notification history."
  alias Mondek.{Release, Repo}

  @published 20_261_227_020_000
  @messages 100_000
  @reservations div(@messages, 10)

  def run do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = Process.whereis(Repo)
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    "127.0.0.1" = Repo.config()[:hostname]
    55441 = Repo.config()[:port]
    for app <- [:ecto_sql, :postgrex], do: {:ok, _} = Application.ensure_all_started(app)
    Application.put_env(:mondek, :notification_destinations, %{destinations: %{}})
    database = "mondek_duration_" <> String.replace(Ecto.UUID.generate(), "-", "")
    config = Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, database)
    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, {history, bytes, version}, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, to: @published, log: false)
          [[@published]] = Repo.query!("SELECT max(version) FROM schema_migrations").rows
          history = NotificationUpgradeHistory.seed(%{})
          seed_archive()
          Repo.query!("ANALYZE", [], timeout: :infinity)

          [[bytes, version]] =
            Repo.query!(
              "SELECT pg_database_size(current_database()), current_setting('server_version')"
            ).rows

          {history, bytes, version}
        end)

      {elapsed, :ok} = :timer.tc(&Release.migrate/0)

      {:ok, versions, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          NotificationUpgradeHistory.verify!(history)
          claims = length(history.claims)
          [[^claims]] = Repo.query!("SELECT count(*) FROM notification_claims").rows
          [[0]] = Repo.query!("SELECT count(*) FROM notification_window_members").rows

          [[@messages]] =
            Repo.query!("""
            SELECT count(DISTINCT o.id) FROM occurrences o
            JOIN attempts a ON a.occurrence_id=o.id AND a.status='accepted'
            JOIN correlation_credits c ON c.occurrence_id=o.id AND c.spent=1
            WHERE o.status='delivered' AND o.collection_revision IS NULL AND NOT o.collection_dirty
            """).rows

          [[@reservations]] =
            Repo.query!("SELECT count(*) FROM correlation_reservations WHERE status='released'").rows

          [[@messages]] =
            Repo.query!("SELECT count(*) FROM oban_jobs WHERE state='completed'").rows

          Repo.query!("SELECT version FROM schema_migrations WHERE version>$1 ORDER BY version", [
            @published
          ]).rows
          |> List.flatten()
        end)

      IO.puts(
        Jason.encode!(%{
          postgres: version,
          pre_upgrade_bytes: bytes,
          delivered: @messages,
          claims: length(history.claims),
          migrations: versions,
          migration_ms: elapsed / 1000
        })
      )
    after
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  defp seed_archive do
    [[owner]] =
      Repo.query!("""
      INSERT INTO incidents(id, assignment_id, stream_id, result_key, health, opened_at,
                            opening_generation, attention_revision, status, closed_at)
      SELECT gen_random_uuid(),assignment_id,id,result_key,'CRIT',now()-interval '2 days',
             1,#{@messages},'closed',now()
      FROM result_streams WHERE result_key='backlog' RETURNING id
      """).rows

    insert(
      @messages,
      """
      INSERT INTO occurrences(id,incident_id,kind,attention_revision,destination,payload,status,inserted_at)
      SELECT gen_random_uuid(),$1,'update',i,'mailto:archive@example.invalid',
             jsonb_build_object('summary',repeat('x',256)),'delivered',now()-(#{@messages}-i)*interval '1 second'
      FROM generate_series(1,#{@messages}) i
      """,
      owner
    )

    insert(
      @messages,
      """
      INSERT INTO attempts(id,occurrence_id,status,started_at,finished_at)
      SELECT gen_random_uuid(),id,'accepted',inserted_at,inserted_at FROM occurrences WHERE incident_id=$1
      """,
      owner
    )

    insert(
      @messages,
      """
      INSERT INTO correlation_credits(occurrence_id,epoch,"limit",spent)
      SELECT id,1,3,1 FROM occurrences WHERE incident_id=$1
      """,
      owner
    )

    insert(
      @messages,
      """
      INSERT INTO oban_jobs(worker,queue,args,state,inserted_at,scheduled_at,completed_at,attempt,max_attempts)
      SELECT 'Mondek.NotificationWorker','notification_control',jsonb_build_object('occurrence_id',id),
             'completed',inserted_at,inserted_at,inserted_at,1,100 FROM occurrences WHERE incident_id=$1
      """,
      owner
    )

    insert(
      @reservations,
      """
      WITH c AS (INSERT INTO correlation_cases(id,title,inserted_at)
                 VALUES(gen_random_uuid(),'Archive',now()) RETURNING id),
      m AS (INSERT INTO correlation_memberships(id,case_id,incident_id,inserted_at)
            SELECT gen_random_uuid(),id,$1,now() FROM c RETURNING id),
      b AS (INSERT INTO correlation_batches(id,case_id,topology_revision,status,payload,destination,
                                           transport,"limit",deadline,inserted_at,terminal_id)
            SELECT gen_random_uuid(),c.id,1,'released','{}',o.destination,'{}',1,o.inserted_at,
                   o.inserted_at,o.id FROM c,occurrences o WHERE incident_id=$1 AND attention_revision%10=0
            RETURNING id,terminal_id)
      INSERT INTO correlation_reservations(id,batch_id,occurrence_id,epoch,membership_id,status)
      SELECT gen_random_uuid(),b.id,b.terminal_id,1,m.id,'released' FROM b,m
      """,
      owner
    )
  end

  defp insert(expected, sql, owner) do
    %{num_rows: ^expected} = Repo.query!(sql, [owner], timeout: :infinity)
  end
end

NotificationUpgradePerformance.run()
