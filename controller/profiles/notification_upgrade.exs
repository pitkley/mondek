# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Run in the controller directory with the local test PostgreSQL service:
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_upgrade.exs
defmodule NotificationUpgrade do
  import ExUnit.Assertions
  alias Mondek.{Release, Repo}

  def verify do
    :test = Mix.env()
    Logger.configure(level: :warning)
    nil = Process.whereis(Repo)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    database = "mondek_upgrade_" <> String.replace(Ecto.UUID.generate(), "-", "")
    config = Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, database)
    Application.put_env(:mondek, Repo, config)
    :ok = Repo.__adapter__().storage_up(config)

    try do
      {:ok, saved, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, to: 20_261_215_100_000, log: false)
          seed()
          saved = history()
          Ecto.Migrator.run(Repo, :up, to: 20_261_215_110_000, log: false)

          # Fail on the last row in UUID order, beyond the first committed chunk.
          Repo.query!("""
          ALTER TABLE occurrences ADD CONSTRAINT interrupt_backfill
          CHECK (obligation_id IS NULL OR id <> 'ffffffff-ffff-ffff-ffff-ffffffffffff')
          """)

          assert_raise Postgrex.Error, ~r/interrupt_backfill/, fn -> Release.migrate() end
          assert [[500]] == Repo.query!("SELECT count(*) FROM notification_obligations").rows
          Repo.query!("ALTER TABLE occurrences DROP CONSTRAINT interrupt_backfill")
          saved
        end)

      Release.migrate()
      Release.migrate()

      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          assert history() == saved

          assert [[501]] ==
                   Repo.query!("""
                   SELECT count(*) FROM occurrences o JOIN notification_obligations n ON o.id=n.id
                   WHERE o.message_version=1 AND o.obligation_id=o.id AND n.recipient='default'
                     AND n.destination_identity=mondek_recipient(o.destination,o.payload)
                   """).rows

          assert [[1]] ==
                   Repo.query!(
                     "SELECT count(*) FROM notification_obligations WHERE purpose='temporary_recovery'"
                   ).rows

          assert [[1]] ==
                   Repo.query!(
                     "SELECT count(*) FROM notification_obligations WHERE legacy_uncredited"
                   ).rows

          assert [%{destination: "mailto:test@example.invalid"}] =
                   Mondek.NotificationOwnership.recoveries(
                     Repo.one!(Mondek.Incident).id,
                     :unresolved
                   )

          Repo.query!("""
          INSERT INTO occurrences (id,incident_id,kind,attention_revision,payload,destination,inserted_at)
          SELECT gen_random_uuid(),id,'resolved',502,'{}','mailto:test@example.invalid',now() FROM incidents
          """)

          assert [["closure"], ["temporary_recovery"]] ==
                   Repo.query!("""
                   SELECT purpose FROM notification_obligations
                   WHERE purpose IN ('temporary_recovery','closure') ORDER BY purpose
                   """).rows
        end)

      IO.puts("Notification upgrade passed after interruption and two restarts")
    after
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  defp history do
    for table <-
          ~w(occurrences attempts correlation_credits correlation_reservations correlation_batches oban_jobs) do
      Repo.query!(
        "SELECT to_jsonb(t) - 'obligation_id' - 'message_version' FROM #{table} t ORDER BY 1"
      ).rows
    end
  end

  defp seed do
    Mondek.Fixtures.seed_source_checks()

    Repo.query!("""
    INSERT INTO incidents (id,assignment_id,health,opened_at,opening_generation,attention_revision)
    SELECT gen_random_uuid(),id,'CRIT',now(),1,501 FROM assignments ORDER BY id LIMIT 1
    """)

    Repo.query!("""
    INSERT INTO occurrences (id,incident_id,kind,attention_revision,payload,destination,status,inserted_at)
    SELECT CASE WHEN i=501 THEN 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid ELSE gen_random_uuid() END,
      incidents.id, CASE i WHEN 1 THEN 'firing' WHEN 2 THEN 'flapping_recovery' ELSE 'update' END,
      i, CASE WHEN i=2 THEN '{"flapping":{"health":"OK","event":"active"}}'::jsonb ELSE '{}' END,
      'mailto:test@example.invalid',
      CASE WHEN i IN (1,2) THEN 'delivered' WHEN i=3 THEN 'exhausted' WHEN i=501 THEN 'pending' ELSE 'superseded' END, now()
    FROM incidents CROSS JOIN generate_series(1,501) i
    """)

    Repo.query!("""
    INSERT INTO attempts (id,occurrence_id,status,started_at,finished_at)
    SELECT gen_random_uuid(),id,CASE WHEN status='delivered' THEN 'accepted' ELSE 'failed_or_ambiguous' END,now(),now()
    FROM occurrences WHERE attention_revision<=3
    """)

    Repo.query!("""
    INSERT INTO correlation_credits (occurrence_id,epoch,"limit",spent,handover_until)
    SELECT id,2,3, CASE WHEN status='exhausted' THEN 3 WHEN status='delivered' THEN 1 ELSE 0 END,
      CASE WHEN status='pending' THEN now()+interval '30 seconds' END
    FROM occurrences WHERE attention_revision<>4
    """)

    Repo.query!("""
    INSERT INTO oban_jobs (worker,args,state,attempt,max_attempts)
    SELECT 'Mondek.NotificationWorker',jsonb_build_object('occurrence_id',id,'mondek_hold_revision',0),'scheduled',1,3
    FROM occurrences WHERE status='pending'
    """)

    Repo.query!("""
    WITH c AS (INSERT INTO correlation_cases (id,title,inserted_at) VALUES (gen_random_uuid(),'Test',now()) RETURNING id),
    m AS (INSERT INTO correlation_memberships (id,case_id,incident_id,inserted_at)
      SELECT gen_random_uuid(),c.id,i.id,now() FROM c,incidents i RETURNING id),
    b AS (INSERT INTO correlation_batches (id,case_id,topology_revision,status,payload,destination,transport,"limit",deadline,inserted_at,terminal_id)
      SELECT gen_random_uuid(),c.id,1,'pending','{}',o.destination,'{}',1,cr.handover_until,now(),gen_random_uuid()
      FROM c,occurrences o JOIN correlation_credits cr ON cr.occurrence_id=o.id WHERE o.status='pending' RETURNING id)
    INSERT INTO correlation_reservations (id,batch_id,occurrence_id,epoch,membership_id,status)
    SELECT gen_random_uuid(),b.id,o.id,2,m.id,'reserved' FROM b,m,occurrences o WHERE o.status='pending'
    """)
  end
end

NotificationUpgrade.verify()
