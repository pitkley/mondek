# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
# Run in the controller directory with the local test PostgreSQL service:
# MIX_ENV=test PGPORT=55433 mix run --no-start profiles/notification_upgrade.exs
defmodule NotificationUpgrade do
  import ExUnit.Assertions
  alias Mondek.{Monitoring, Release, Repo}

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
      {:ok, {saved, expected}, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          Ecto.Migrator.run(Repo, :up, to: 20_261_215_100_000, log: false)
          # Only this profile's throwaway database. The next pool must override
          # a non-UTC database default before any scheduling or migration SQL.
          Repo.query!("ALTER DATABASE #{database} SET timezone TO 'Asia/Tokyo'")
          seed()
          expected = seed_owner_cases()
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
          {saved, expected}
        end)

      # Stop at the last published 0.0.18 migration first. Force a mismatch
      # on the very last row to prove the first verified page survives.
      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          assert [["UTC"]] == Repo.query!("SHOW timezone").rows
          Ecto.Migrator.run(Repo, :up, to: 20_261_222_210_000, log: false)

          damage_or_restore_endpoint("mailto:incorrect@example.invalid")

          assert_raise RuntimeError, ~r/endpoint ownership mismatch/, &Release.migrate/0

          assert [[500, 500]] ==
                   Repo.query!("SELECT messages,roots FROM notification_ownership_check").rows

          damage_or_restore_endpoint("mailto:test@example.invalid")
        end)

      Release.migrate()
      Release.migrate()

      {:ok, _, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          assert [[0]] ==
                   Repo.query!(
                     "SELECT count(*) FROM occurrences WHERE projection IS NOT NULL OR monitoring_dispatch_id IS NOT NULL"
                   ).rows

          assert history() == saved

          assert [[0, 0, 0]] ==
                   Repo.query!("""
                   SELECT (SELECT count(*) FROM occurrences WHERE collection_revision IS NOT NULL OR collection_dirty IS DISTINCT FROM false),
                          (SELECT count(*) FROM notification_windows),
                          (SELECT count(*) FROM notification_window_members)
                   """).rows

          # A migrated receipt does not establish a historical intended set.
          assert [[0]] == Repo.query!("SELECT count(*) FROM notification_events").rows
          verify_monitoring_members()

          assert [[held, held]] =
                   Repo.query!("""
                   SELECT count(*), count(*) FILTER (WHERE o.held_job_id = j.id
                     AND o.next_due_at IS NOT NULL AND o.processed_revision = 0)
                   FROM occurrences o JOIN oban_jobs j ON j.args->>'occurrence_id' = o.id::text
                   WHERE j.worker = 'Mondek.NotificationWorker' AND j.state = 'scheduled'
                   """).rows

          assert held > 0
          verify_queue_handover()

          assert [[0]] ==
                   Repo.query!("""
                   SELECT count(*) FROM occurrences o JOIN attempts a ON a.occurrence_id=o.id
                   WHERE o.first_eligible_at IS NULL OR o.first_eligible_at > a.started_at
                   """).rows

          for {id, identity} <- expected do
            assert [identity] ==
                     Repo.query!(
                       """
                       SELECT owner_kind, owner_id, evidence_key, purpose, boundary
                       FROM notification_obligations WHERE id=$1
                       """,
                       [id]
                     ).rows
          end

          assert [[501 + length(expected)]] ==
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
                     Repo.get_by!(Mondek.Incident, status: "open").id,
                     :unresolved
                   )

          Repo.query!("""
          INSERT INTO occurrences (id,incident_id,kind,attention_revision,payload,destination,inserted_at)
          SELECT gen_random_uuid(),id,'resolved',502,'{}','mailto:test@example.invalid',now() FROM incidents WHERE status='open'
          """)

          assert [["closure"], ["temporary_recovery"]] ==
                   Repo.query!("""
                   SELECT purpose FROM notification_obligations
                   WHERE owner_kind='individual' AND purpose IN ('temporary_recovery','closure') ORDER BY purpose
                   """).rows
        end)

      IO.puts("Notification upgrade passed after interruption and two restarts")
    after
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  # Simulate damaged historical data in this disposable database only.
  defp damage_or_restore_endpoint(address) do
    Repo.transaction(fn ->
      Repo.query!("ALTER TABLE notification_obligations DISABLE TRIGGER immutable_obligation")

      Repo.query!(
        """
        UPDATE notification_obligations SET destination_identity=mondek_recipient($1,'{}')
        WHERE id='ffffffff-ffff-ffff-ffff-ffffffffffff'
        """,
        [address]
      )

      Repo.query!("ALTER TABLE notification_obligations ENABLE TRIGGER immutable_obligation")
    end)
  end

  # Cross two page boundaries and simulate an interrupted queue handover.
  # Preserve the migrated held jobs and every field other than queue.
  defp verify_queue_handover do
    Repo.query!("""
    INSERT INTO oban_jobs (worker, queue, args, state, attempt, max_attempts)
    SELECT 'Mondek.CorrelationDeliveryWorker', 'notification_control',
           jsonb_build_object('case_id', gen_random_uuid()), 'retryable', 1, 3
    FROM generate_series(1,205)
    """)

    Repo.query!("""
    UPDATE oban_jobs SET queue='notification_cases' WHERE id IN
      (SELECT id FROM oban_jobs WHERE worker='Mondek.CorrelationDeliveryWorker' ORDER BY id LIMIT 100)
    """)

    Repo.query!("""
    UPDATE oban_jobs SET state='executing', attempted_at=now()-interval '3 minutes'
    WHERE id=(SELECT max(id) FROM oban_jobs WHERE worker='Mondek.CorrelationDeliveryWorker')
    """)

    history = fn ->
      Repo.query!("SELECT to_jsonb(j) - 'queue' FROM oban_jobs j ORDER BY id").rows
    end

    before = history.()

    # First adoption of a second endpoint must not infer missing intent
    # from old obligations, including the original open closure debt.
    path = Path.join(System.tmp_dir!(), Ecto.UUID.generate() <> ".json")

    entries =
      for id <- ~w(test new),
          do: %{
            type: "smtp",
            id: id,
            label: id,
            host: "relay",
            from: "sender@example.invalid",
            to: id <> "@example.invalid"
          }

    try do
      File.write!(
        path,
        Jason.encode!(%{active: ~w(test new), revision: 1, destinations: entries})
      )

      File.chmod!(path, 0o600)
      config = Mondek.NotificationDestinations.load!(path)
      Application.put_env(:mondek, :notification_destinations, config)
      Application.put_env(:mondek, :notification_adapter, :smtp)
    after
      File.rm(path)
    end

    saved = history()

    for _ <- 1..2 do
      {:ok, {_generation, 1}} = Mondek.NotificationActivation.activate()
      assert history.() == before
      assert Enum.drop(history(), -1) == Enum.drop(saved, -1)
      assert [[0]] == Repo.query!("SELECT count(*) FROM notification_events").rows

      assert [[205]] ==
               Repo.query!("""
               SELECT count(*) FROM oban_jobs WHERE worker='Mondek.CorrelationDeliveryWorker'
                 AND args ? 'case_id' AND queue='notification_cases'
               """).rows
    end
  end

  defp history do
    for table <-
          ~w(occurrences attempts correlation_credits correlation_reservations correlation_batches oban_jobs) do
      Repo.query!("""
      SELECT to_jsonb(t) - 'obligation_id' - 'message_version' - 'held_job_id' - 'hold_reasons'
        - 'projection' - 'monitoring_dispatch_id' - 'processed_revision' - 'next_due_at' - 'first_eligible_at' - 'transport_expires_at' - 'collection_revision' - 'collection_dirty' FROM #{table} t ORDER BY 1
      """).rows
    end
  end

  defp seed_owner_cases do
    [[individual]] = Repo.query!("SELECT id FROM incidents").rows

    [[loss]] =
      Repo.query!("""
      INSERT INTO monitoring_incidents
        (id,scope_key,scope_kind,source_id,label,opened_at,member_count,attention_revision,status,closed_at,closure_reason)
      VALUES (gen_random_uuid(),'coverage:fixture','coverage','fixture','Coverage',now(),1,3,'closed',now(),'monitoring_restored')
      RETURNING id
      """).rows

    [[condition]] =
      Repo.query!("""
      INSERT INTO condition_incidents
        (id,namespace,key,label,health,opened_at,attention_revision,status,closed_at,closure_reason)
      VALUES (gen_random_uuid(),'fixture','disk','Disk','WARN',now(),2,'closed',now(),'measured_recovery')
      RETURNING id
      """).rows

    Repo.query!("""
    INSERT INTO observations
      (id,assignment_id,installation_id,session_id,generation,sequence,started_at,evaluated_at,received_at,payload,disposition)
    SELECT gen_random_uuid(),assignment_id,gen_random_uuid(),gen_random_uuid(),1,1,now(),now(),now(),'{}','current'
    FROM result_streams ORDER BY assignment_id DESC LIMIT 1
    """)

    Repo.query!("""
    INSERT INTO incidents
      (id,assignment_id,stream_id,health,opened_at,opening_generation,condition_incident_id,
       opening_observation_id,latest_observation_id,status,closed_at,closure_reason)
    SELECT gen_random_uuid(),o.assignment_id,s.id,'WARN',now(),1,g.id,o.id,o.id,'closed',now(),'measured_recovery'
    FROM observations o JOIN result_streams s USING (assignment_id) CROSS JOIN condition_incidents g
    """)

    facts =
      Repo.query!("""
      INSERT INTO condition_facts
        (id,condition_incident_id,kind,key,label,opened_at,opening_observation_id,opening_incident_id,ended_at,end_reason)
      SELECT gen_random_uuid(),i.condition_incident_id,f.kind,f.key,f.key,now(),i.opening_observation_id,i.id,now(),'evidence_ended'
      FROM incidents i CROSS JOIN (VALUES ('severity','WARN'), ('impact','blocked')) f(kind,key)
      WHERE i.condition_incident_id IS NOT NULL RETURNING id
      """).rows

    assert length(facts) == 2

    shared = %{condition_incident_id: condition}
    gap = %{monitoring_incident_id: loss}
    episode = Ecto.UUID.generate()

    facts =
      for [fact] <- facts do
        message(Map.put(shared, :condition_fact_id, fact), "firing", 1, %{}, [
          "condition",
          condition,
          Ecto.UUID.load!(fact),
          "failure",
          nil
        ])
      end

    boundaries =
      for {revision, kind, event, episode_id, purpose} <- [
            {5, "flapping_started", "started", episode, "flap_start"},
            {6, "flapping_ended", "ended", episode, "flap_end"},
            {7, "flapping_started", "started", nil, "flap_start"},
            {8, "flapping_ended", "ended", nil, "flap_end"},
            {9, "firing", "started", episode, "failure"}
          ] do
        id = Ecto.UUID.bingenerate()

        flap =
          if episode_id,
            do: %{"event" => event, "episode_id" => episode_id},
            else: %{"event" => event}

        evidence =
          if kind == "firing", do: "9", else: "#{revision}/#{episode_id || Ecto.UUID.load!(id)}"

        boundary = if event == "started", do: "flap_start", else: "flap_end"

        message(%{incident_id: individual, id: id}, kind, revision, %{"flapping" => flap}, [
          "individual",
          individual,
          evidence,
          purpose,
          boundary
        ])
      end

    seed_monitoring_members() ++
      facts ++
      boundaries ++
      [
        message(shared, "resolved", 2, %{}, ["condition", condition, "closure", "closure", nil]),
        message(gap, "firing", 1, %{}, ["monitoring", loss, "1", "failure", nil]),
        message(gap, "firing", 2, %{}, ["monitoring", loss, "2", "failure", nil]),
        message(gap, "resolved", 3, %{}, ["monitoring", loss, "3", "closure", nil])
      ]
  end

  defp seed_monitoring_members do
    since = ~U[2026-12-14 08:00:00.123456Z]
    timestamp = Monitoring.iso(since)
    gap = Ecto.UUID.bingenerate()
    incident = Ecto.UUID.bingenerate()
    details = %{"key" => "live", "coverage_id" => "live"}
    member = Map.merge(details, %{"since_at" => timestamp, "ready_at" => timestamp})

    Repo.insert_all("monitoring_gaps", [
      %{
        key: "live",
        identity: gap,
        scope_key: "coverage:fixture",
        details: details,
        notice_revision: 2,
        since_at: DateTime.to_naive(since),
        ready_at: DateTime.to_naive(since)
      }
    ])

    Repo.insert_all("monitoring_incidents", [
      %{
        id: incident,
        scope_key: "coverage:fixture",
        scope_kind: "coverage",
        source_id: "fixture",
        label: "Coverage",
        opened_at: DateTime.to_naive(since),
        active_gap_ids: [gap],
        attention_revision: 2,
        member_snapshot: [member],
        member_count: 1
      }
    ])

    # The still-live gap also appears in an older, truncated firing. Its
    # presence cannot establish the complete membership of that notice.
    older =
      for i <- 1..99 do
        %{member | "key" => "old-#{i}", "coverage_id" => "old-#{i}"}
      end

    for {revision, snapshot, count} <- [{1, [member | older], 101}, {2, [member], 1}] do
      message(
        %{monitoring_incident_id: incident},
        "firing",
        revision,
        %{"member_snapshot" => snapshot, "member_count" => count},
        ["monitoring", incident, to_string(revision), "failure", nil]
      )
    end
  end

  defp verify_monitoring_members do
    [[gap, incident, member, occurrence]] =
      Repo.query!("""
      SELECT g.identity, i.id, i.member_snapshot[1], o.id
      FROM monitoring_incidents i JOIN monitoring_gaps g ON g.identity = ANY(i.active_gap_ids)
      JOIN occurrences o ON o.monitoring_incident_id=i.id
      WHERE i.status='open' AND o.attention_revision=2
      """).rows

    assert [[gap, incident, member, nil]] ==
             Repo.query!(
               "SELECT gap_id, incident_id, member, evidence FROM monitoring_interruptions"
             ).rows

    assert [[incident, occurrence]] ==
             Repo.query!("SELECT incident_id, obligation_id FROM monitoring_openings").rows

    assert [[occurrence, gap, 1]] ==
             Repo.query!("SELECT occurrence_id, gap_id, position FROM monitoring_notice_members").rows
  end

  defp message(owner, kind, revision, payload, expected) do
    id = Map.get_lazy(owner, :id, &Ecto.UUID.bingenerate/0)

    row =
      Map.merge(owner, %{
        id: id,
        kind: kind,
        attention_revision: revision,
        payload: payload,
        destination: "mailto:test@example.invalid",
        status: if(Map.has_key?(payload, "member_snapshot"), do: "pending", else: "superseded"),
        inserted_at: NaiveDateTime.utc_now()
      })

    Repo.insert_all("occurrences", [row])
    Repo.insert_all("correlation_credits", [%{occurrence_id: id, epoch: 1, limit: 3, spent: 0}])
    {id, expected}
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

defmodule NotificationCutover do
  import Ecto.Query
  import ExUnit.Assertions

  alias Mondek.{
    Fixtures,
    Monitoring,
    NotificationDelivery,
    NotificationDestinations,
    NotificationOwnership,
    NotificationPolicy,
    NotificationProjectPreview,
    NotificationWorker,
    Occurrence,
    Release,
    Repo
  }

  def init(owner), do: owner

  def call(conn, owner) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    [id] = Plug.Conn.get_req_header(conn, "x-mondek-occurrence")
    send(owner, {:receipt, conn.request_path, id, Jason.decode!(body)["notification"]["id"]})
    Plug.Conn.send_resp(conn, 204, "")
  end

  def verify do
    :test = Mix.env()
    nil = System.get_env("DATABASE_URL")
    nil = System.get_env("MONDEK_NOTIFICATION_CONFIG_FILE")
    :manual = Application.fetch_env!(:mondek, Oban)[:testing]
    false = Application.fetch_env!(:mondek, :sweep_enabled)
    nil = Process.whereis(Repo)
    {:ok, _} = Application.ensure_all_started(:bandit)
    {:ok, server} = Bandit.start_link(plug: {__MODULE__, self()}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    database = "mondek_cutover_" <> String.replace(Ecto.UUID.generate(), "-", "")
    path = Path.join(System.tmp_dir!(), database <> ".json")

    config =
      Repo.config()
      |> Keyword.delete(:url)
      |> Keyword.merge(database: database, pool: DBConnection.ConnectionPool)

    Application.put_env(:mondek, Repo, config)
    Application.put_env(:mondek, :public_url, "http://127.0.0.1:#{port}")
    :ok = Repo.__adapter__().storage_up(config)

    try do
      configure(path, port, 1, ~w(a b))

      {:ok, {id, saved}, _} =
        Ecto.Migrator.with_repo(Repo, fn _ ->
          assert [["UTC"]] == Repo.query!("SHOW timezone").rows
          Ecto.Migrator.run(Repo, :up, to: 20_261_222_210_000, log: false)
          {seed(), history()}
        end)

      for _ <- 1..2 do
        Release.migrate()
        {:ok, _} = Application.ensure_all_started(:mondek)
        assert saved == history()
        :ok = Application.stop(:mondek)
      end

      configure(path, port, 2, ["b"])
      {:ok, _} = Application.ensure_all_started(:mondek)
      install()
      assert {:snooze, 30} = NotificationWorker.perform(job(id))
      :ok = Application.stop(:mondek)
      {:ok, _} = Application.ensure_all_started(:mondek)
      assert {:snooze, 30} = NotificationWorker.perform(job(id))
      assert saved == history()
      {:ok, review} = NotificationPolicy.review_removal()
      assert {:ok, 2} = NotificationPolicy.remove(review.review_token, 1, "profile", live: true)
      assert saved == history()
      deliver(id)
      assert Repo.get!(Mondek.CorrelationCredit, id).spent == 2

      {:ok, _} = Fixtures.connect()
      assert "current" == Fixtures.disposition(Fixtures.ingest(Fixtures.measurement("OK", 2)))
      recovery = Repo.get_by!(Occurrence, kind: "resolved")
      assert recovery.destination == "webhook:a"
      deliver(recovery.id)
      assert Repo.get!(Mondek.CorrelationCredit, recovery.id).spent == 1
      refute_receive {:receipt, _, _, _}

      IO.puts(
        "0.0.18 upgrade, live adoption, reviewed policy rollback and original loopback receipts passed"
      )
    after
      Application.stop(:mondek)
      Supervisor.stop(server)
      File.rm(path)
      :ok = Repo.__adapter__().storage_down(config)
    end
  end

  # Manual Oban keeps scheduling deterministic. Exercise the real persisted
  # job and transport, including the inactive destination's drain slot.
  defp job(id) do
    Repo.one!(
      from j in Oban.Job,
        where:
          j.worker == "Mondek.NotificationWorker" and
            fragment("?->>'occurrence_id' = ?", j.args, ^id)
    )
  end

  defp deliver(id) do
    job = job(id)
    assert job.queue == "notification_drain_1"
    assert :ok = NotificationWorker.perform(job)
    assert_receive {:receipt, "/a", ^id, ^id}, 1000
    assert Repo.get!(Occurrence, id).status == "delivered"
    assert :ok = NotificationWorker.perform(job)
  end

  defp configure(path, port, revision, active) do
    entries =
      for id <- ~w(a b),
          do: %{id: id, label: id, type: "webhook", url: "http://127.0.0.1:#{port}/#{id}"}

    File.write!(path, Jason.encode!(%{revision: revision, active: active, destinations: entries}))
    File.chmod!(path, 0o600)
    config = NotificationDestinations.load!(path)
    Application.put_env(:mondek, :notification_destinations, config)
    Application.put_env(:mondek, :notification_adapter, :webhook)
    Application.put_env(:mondek, :webhook, config.webhook)
  end

  defp install do
    runner = Fixtures.control()["installation_id"]

    manifest = %{
      "version" => 1,
      "operator" => %{"recipient" => "ops", "destination" => "b"},
      "recipients" => [%{"id" => "ops", "destinations" => ~w(a b), "fallback" => "b"}],
      "mappings" => [
        %{
          "id" => "health",
          "recipient" => "ops",
          "match" => %{
            "kind" => "health",
            "runner_id" => runner,
            "source_id" => "controller-fixture-source"
          }
        },
        %{
          "id" => "loss",
          "recipient" => "ops",
          "match" => %{"kind" => "runner", "runner_id" => runner}
        }
      ],
      "routes" => []
    }

    {:ok, %{valid: true} = review} = NotificationProjectPreview.review(%{"manifest" => manifest})

    assert {:ok, 1} =
             NotificationPolicy.install(manifest, review.review_token, 0, "profile", live: true)
  end

  # Exercise the published schema with frozen webhook bytes, without
  # running a newer controller against that old schema.
  defp seed do
    Fixtures.seed_source_checks()

    [[owner]] =
      Repo.query!(
        """
        INSERT INTO incidents(id, assignment_id, stream_id, result_key, health, opened_at, opening_generation, attention_revision)
        SELECT gen_random_uuid(),assignment_id,id,result_key,'CRIT',$1,1,1 FROM result_streams WHERE result_key='capacity'
        RETURNING id
        """,
        [Fixtures.at()]
      ).rows

    [id, _] =
      for target <- NotificationDelivery.active_targets() do
        id = Ecto.UUID.generate()

        content = %{
          "occurrence_id" => id,
          "incident_id" => Ecto.UUID.load!(owner),
          "kind" => "firing",
          "health" => "CRIT",
          "created_at" => Monitoring.iso(Fixtures.at())
        }

        {payload, destination} =
          NotificationDelivery.snapshot(content, "Capacity", "Disk full", "CRIT", target)

        retry = destination == "webhook:a"

        Repo.insert_all("occurrences", [
          %{
            id: Ecto.UUID.dump!(id),
            incident_id: owner,
            kind: "firing",
            attention_revision: 1,
            payload: payload,
            destination: destination,
            status: if(retry, do: "retrying", else: "pending"),
            inserted_at: Fixtures.at(),
            transport_expires_at: unless(retry, do: DateTime.add(Monitoring.now(), 3600))
          }
        ])

        Repo.query!(
          "INSERT INTO correlation_credits(occurrence_id,epoch,\"limit\",spent) VALUES ($1,1,3,$2)",
          [Ecto.UUID.dump!(id), if(retry, do: 1, else: 0)]
        )

        id
      end

    Repo.query!(
      """
      INSERT INTO attempts(id,occurrence_id,status,started_at,finished_at)
      VALUES (gen_random_uuid(),$1,'failed_or_ambiguous',now(),now())
      """,
      [Ecto.UUID.dump!(id)]
    )

    Repo.query!(
      """
      INSERT INTO oban_jobs(worker,queue,args,state,attempt,max_attempts)
      VALUES ('Mondek.NotificationWorker','notifications',
        jsonb_build_object('occurrence_id',$1::text,'delivery_channel','webhook_http'),'retryable',1,100)
      """,
      [id]
    )

    target = NotificationDelivery.active_target()
    key = NotificationOwnership.key(target)
    episode = Ecto.UUID.generate()

    [[event]] =
      Repo.query!("""
      INSERT INTO notification_events(id,owner_id,kind,replay_key,inserted_at,generation)
      SELECT gen_random_uuid(),id,'individual',gen_random_uuid()::text,now(),1 FROM result_streams WHERE result_key='backlog'
      RETURNING id
      """).rows

    Repo.query!(
      """
      INSERT INTO notification_event_facts(event_id,destination_identity,destination_id,native_id,outcome,reason)
      VALUES ($1,$2,'a',$3,'deferred','sustain')
      """,
      [event, key, "episode:" <> episode]
    )

    Repo.query!("UPDATE result_streams SET flap_delivery=$1 WHERE result_key='backlog'", [
      %{
        "deferred" => "started",
        "deferred_targets" => %{key => target},
        "deferred_event_id" => Ecto.UUID.load!(event),
        "deferred_episode" => episode
      }
    ])

    id
  end

  defp history do
    for table <-
          ~w(notification_obligations attempts correlation_credits notification_events notification_event_facts) do
      Repo.query!("SELECT to_jsonb(t) FROM #{table} t ORDER BY 1").rows
    end ++
      [
        Repo.query!("SELECT id,flap_delivery FROM result_streams ORDER BY id").rows,
        Repo.query!(
          "SELECT id,obligation_id,status,payload,transport_expires_at FROM occurrences ORDER BY id"
        ).rows
      ]
  end
end

NotificationUpgrade.verify()
NotificationCutover.verify()
