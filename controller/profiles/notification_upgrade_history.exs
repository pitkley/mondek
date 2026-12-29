# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule NotificationUpgradeHistory do
  @moduledoc """
  Seed the published 0.0.19 schema directly. The old jobs are scheduled
  beyond the rehearsal and use an unavailable destination. The new controller
  must preserve their state through migration, startup and crash recovery.
  """
  alias Mondek.{Fixtures, Repo}

  @destination "mailto:history@example.invalid"

  def seed(manifest) do
    Fixtures.seed_source_checks()

    endpoints =
      Mondek.NotificationActivation.endpoint_identities(
        Application.fetch_env!(:mondek, :notification_destinations)
      )

    Repo.query!(
      "INSERT INTO notification_policy_snapshots(revision,manifest,endpoints,actor,live) VALUES(1,$1,$2,'test',true)",
      [manifest, endpoints]
    )

    Repo.query!("UPDATE notification_policy_pointer SET revision=1")

    [[event]] =
      Repo.query!("""
        WITH e AS (
          INSERT INTO notification_events(id,owner_id,kind,replay_key,inserted_at,generation)
          SELECT gen_random_uuid(),id,'individual',gen_random_uuid()::text,now(),1
          FROM result_streams WHERE result_key='capacity' RETURNING id,owner_id
        )
        INSERT INTO notification_decision_work(event_id,kind,owner_id,policy_revision,evidence)
        SELECT e.id,'individual',s.id,1,jsonb_build_object('assignment_id',s.assignment_id,
          'boundary','{"kind":"firing"}'::jsonb,'facts','[]'::jsonb,'outcome','created')
        FROM e JOIN result_streams s ON s.id=e.owner_id RETURNING event_id::text
      """).rows

    [[incident]] =
      Repo.query!("""
      INSERT INTO incidents(id, assignment_id, stream_id, result_key, health, opened_at,
                            opening_generation, attention_revision)
      SELECT gen_random_uuid(),assignment_id,id,result_key,'CRIT',now(),1,7
      FROM result_streams WHERE result_key='capacity' RETURNING id
      """).rows

    # This peer would be eligible for retention without the pending
    # receipt. Only the leader's id appears in the scheduled job.
    [[closed]] =
      Repo.query!("""
      INSERT INTO incidents(id, assignment_id, stream_id, result_key, health, opened_at,
                            opening_generation, attention_revision, status, closed_at)
      SELECT gen_random_uuid(),assignment_id,id,result_key,'CRIT',now()-interval '101 days',
             1,1,'closed',now()-interval '100 days'
      FROM result_streams WHERE result_key='readiness' RETURNING id
      """).rows

    [[loss]] =
      Repo.query!("""
      INSERT INTO monitoring_incidents(id,scope_key,scope_kind,source_id,label,opened_at,
                                      status,closed_at,closure_reason,active_gap_ids,member_count,member_snapshot)
      VALUES (gen_random_uuid(),'coverage:history','coverage','history','History',
              now()-interval '1 hour','closed',now(),'monitoring_restored','{}',1,'{}') RETURNING id
      """).rows

    native = message(incident, 1, :legacy, "delivering")
    reserved = message(incident, 2, :legacy, "pending")
    direct = message(incident, 3, :named, "superseded", event)
    member = message(incident, 4, :named, "superseded")
    peer = message(closed, 1, :named, "superseded")
    paused = message(incident, 5, :named, "pending")
    exhausted = message(incident, 6, :named, "exhausted")
    monitoring = message(loss, 7, :monitoring, "delivering")

    # A previous executor died before recording an outcome. Its ambiguous
    # attempt and debit survive, but the newer attempt owns the claim.
    Repo.query!(
      "INSERT INTO attempts(id,occurrence_id,status,started_at) VALUES(gen_random_uuid(),$1,'started',now()-interval '2 minutes')",
      [native.id]
    )

    Repo.query!("UPDATE correlation_credits SET spent=2 WHERE occurrence_id=$1", [native.id])

    # A reviewed successor inherits the credit. The pending direct receipt
    # still names version one and must retain that identity and epoch.
    Repo.query!(
      "UPDATE occurrences SET transport_expires_at=now()+interval '1 day' WHERE id=$1",
      [direct.id]
    )

    [[successor]] =
      Repo.query!(
        """
          INSERT INTO occurrences(id,incident_id,kind,attention_revision,destination,payload,status,
            inserted_at,projection,obligation_id,message_version,transport_expires_at)
          SELECT gen_random_uuid(),incident_id,kind,attention_revision,destination,payload,'pending',
            now(),projection || '{"reviewer":"operator"}',obligation_id,2,transport_expires_at
          FROM occurrences WHERE id=$1 RETURNING id
        """,
        [direct.id]
      ).rows

    Repo.query!("UPDATE correlation_credits SET occurrence_id=$2 WHERE occurrence_id=$1", [
      direct.id,
      successor
    ])

    batch = reserve(incident, reserved)

    Repo.query!(
      """
        INSERT INTO oban_jobs(worker,queue,args,state,scheduled_at,attempt,max_attempts)
        VALUES ('Mondek.CorrelationDeliveryWorker','notification_control',$1,'scheduled',now()+interval '1 day',0,100)
      """,
      [%{"batch_id" => Ecto.UUID.load!(batch)}]
    )

    group = Ecto.UUID.bingenerate()
    job = job(member, %{"group" => Ecto.UUID.load!(group)})

    bodies = for row <- [member, peer], do: %{"fact_id" => Ecto.UUID.load!(row.id)}

    digest =
      :crypto.hash(
        :sha256,
        Jason.encode!(%{"kind" => "exact_case", "members" => bodies, "count" => 2})
      )

    Repo.query!(
      """
      INSERT INTO notification_envelope_members(attempt_id,envelope_id,position,digest,leader_job_id)
      VALUES ($1,$2,0,$5,$3),
             ($4,$2,1,$5,$3)
      """,
      [member.attempt, group, job, peer.attempt, digest]
    )

    job(direct, %{"attempt" => Ecto.UUID.load!(direct.attempt)})
    job(native)
    job(reserved)
    job(monitoring)
    held = job(paused)

    Repo.query!(
      """
      UPDATE occurrences SET held_job_id=$2,processed_revision=gate_revision,
        hold_reasons=ARRAY['acknowledgement'],next_due_at=now()+interval '1 day'
      WHERE id=$1
      """,
      [paused.id, held]
    )

    ids = [
      successor
      | Enum.map([native, reserved, direct, member, peer, paused, exhausted, monitoring], & &1.id)
    ]

    claims = [
      claim(native, "native", native.attempt, native.attempt),
      claim(reserved, "reservation", batch, batch),
      claim(direct, "direct", direct.attempt, direct.attempt),
      claim(member, "case", member.attempt, group),
      claim(peer, "case", peer.attempt, group)
    ]

    %{
      ids: ids,
      group: group,
      reserved: reserved.id,
      successor: successor,
      peer: closed,
      accepted: Enum.sort([direct.attempt, member.attempt, peer.attempt]),
      batch: batch,
      claims: Enum.sort(claims),
      history: history(ids)
    }
  end

  def settle!(snapshot) do
    jobs =
      Repo.query!("SELECT id FROM oban_jobs WHERE args ? 'receipt' AND state='scheduled'").rows

    2 = length(jobs)

    for [id] <- jobs do
      job = Repo.get!(Oban.Job, id)
      :ok = Mondek.RoutedNotificationWorker.perform(job)
      # Manual execution has no Oban executor to acknowledge success.
      Repo.query!("UPDATE oban_jobs SET state='completed',completed_at=now() WHERE id=$1", [id])
    end

    {:ok, _} =
      Repo.transaction(fn ->
        row = Repo.get!(Mondek.Occurrence, Ecto.UUID.load!(snapshot.reserved))
        Mondek.CorrelationDelivery.lock_native!(row)
        Mondek.CorrelationDelivery.release_pending!(row.id)
      end)

    [["released"]] =
      Repo.query!("SELECT status FROM correlation_batches WHERE id=$1", [snapshot.batch]).rows

    [["delivered"]] =
      Repo.query!("SELECT status FROM occurrences WHERE id=$1", [snapshot.successor]).rows

    accepted = snapshot.accepted

    ^accepted =
      Repo.query!(
        "SELECT id FROM attempts WHERE occurrence_id=ANY($1) AND status='accepted' ORDER BY id",
        [snapshot.ids]
      ).rows
      |> List.flatten()

    native = Enum.filter(snapshot.claims, fn [_, _, _, _, _, kind, _] -> kind == "native" end)

    ^native =
      Repo.query!(
        "SELECT obligation_id,occurrence_id,version,epoch,token,kind,claimant FROM notification_claims"
      ).rows

    true = history(snapshot.ids)["correlation_credits"] == snapshot.history["correlation_credits"]
    {:ok, _} = Mondek.RetentionSweeper.sweep(Mondek.Monitoring.now())
    [] = Repo.query!("SELECT id FROM incidents WHERE id=$1", [snapshot.peer]).rows
    :ok
  end

  defp claim(row, kind, token, owner), do: [row.id, row.id, 1, 2, token, kind, owner]

  def verify!(%{ids: ids, claims: expected, history: saved}) do
    for {table, rows} <- history(ids) do
      if saved[table] != rows, do: raise("upgrade changed historical rows in #{table}")
    end

    [[0]] =
      Repo.query!(
        """
        SELECT count(*) FROM occurrences o LEFT JOIN notification_window_members m ON m.occurrence_id=o.id
        WHERE o.id=ANY($1) AND (o.collection_revision IS NOT NULL OR o.collection_dirty OR m.occurrence_id IS NOT NULL)
        """,
        [ids]
      ).rows

    ^expected =
      Repo.query!(
        """
        SELECT obligation_id,occurrence_id,version,epoch,token,kind,claimant
        FROM notification_claims WHERE obligation_id=ANY($1) OR occurrence_id=ANY($1)
        ORDER BY obligation_id
        """,
        [ids]
      ).rows

    :ok
  end

  defp message(owner, revision, type, status, event \\ nil) do
    id = Ecto.UUID.bingenerate()
    attempt = Ecto.UUID.bingenerate()
    loss = type == :monitoring
    spent = if status == "pending", do: 0, else: 1

    Repo.query!(
      """
      INSERT INTO occurrences(id,incident_id,monitoring_incident_id,kind,attention_revision,
                              destination,payload,status,inserted_at,projection)
      SELECT $1,$2,$3,$4,$5::bigint,$6,'{}',$7,now(),
        CASE WHEN $8 THEN jsonb_build_object(
          'body',jsonb_build_object('fact_id',$1::uuid::text),'recipient','history','owner_kind','individual','purpose','failure','key',$5::bigint::text,
          'event',$9::text,'revision',1,'delivery_class','routine','endpoint',mondek_recipient($6,'{}'))
        END
      """,
      [
        id,
        unless(loss, do: owner),
        if(loss, do: owner),
        if(loss, do: "resolved", else: "firing"),
        revision,
        @destination,
        status,
        type == :named,
        event
      ]
    )

    Repo.query!(
      """
      INSERT INTO correlation_credits(occurrence_id,epoch,"limit",spent)
      VALUES ($1,2,$2,$3)
      """,
      [id, if(status == "exhausted", do: 1, else: 3), spent]
    )

    if spent == 1 do
      Repo.query!(
        """
        INSERT INTO attempts(id,occurrence_id,status,started_at,finished_at)
        VALUES ($1,$2,$3,now(),CASE WHEN $3='started' THEN NULL ELSE now() END)
        """,
        [attempt, id, if(status == "exhausted", do: "failed_or_ambiguous", else: "started")]
      )
    end

    %{id: id, attempt: attempt, named: type == :named}
  end

  defp job(row, receipt \\ nil) do
    worker =
      if row.named, do: "Mondek.RoutedNotificationWorker", else: "Mondek.NotificationWorker"

    id = Ecto.UUID.load!(row.id)
    args = %{"occurrence_id" => id}

    args =
      if receipt do
        details = %{"class" => "routine", "accepted" => true, "wait" => nil, "message" => id}
        Map.put(args, "receipt", Map.merge(receipt, details))
      else
        args
      end

    [[job]] =
      Repo.query!(
        """
        INSERT INTO oban_jobs(worker,queue,args,state,scheduled_at,attempt,max_attempts)
        VALUES ($1,'notification_control',$2,'scheduled',now()+interval '1 day',1,100) RETURNING id
        """,
        [worker, args]
      ).rows

    job
  end

  defp reserve(incident, row) do
    [[batch]] =
      Repo.query!(
        """
        WITH c AS (INSERT INTO correlation_cases(id,title,inserted_at)
                   VALUES(gen_random_uuid(),'History',now()) RETURNING id),
        m AS (INSERT INTO correlation_memberships(id,case_id,incident_id,inserted_at)
              SELECT gen_random_uuid(),c.id,$1,now() FROM c RETURNING id),
        b AS (INSERT INTO correlation_batches(id,case_id,topology_revision,status,payload,destination,
                                             transport,"limit",deadline,inserted_at,terminal_id)
              SELECT gen_random_uuid(),c.id,1,'pending','{}',$2,'{}',1,now()+interval '1 day',
                     now(),gen_random_uuid() FROM c RETURNING id)
        INSERT INTO correlation_reservations(id,batch_id,occurrence_id,epoch,membership_id,status)
        SELECT gen_random_uuid(),b.id,$3,2,m.id,'reserved' FROM b,m RETURNING batch_id
        """,
        [incident, @destination, row.id]
      ).rows

    batch
  end

  defp history(ids) do
    for {table, filter} <- [
          {"occurrences", "id=ANY($1)"},
          {"notification_events",
           "id::text IN (SELECT projection->>'event' FROM occurrences WHERE id=ANY($1))"},
          {"notification_obligations", "id=ANY($1)"},
          {"attempts", "occurrence_id=ANY($1)"},
          {"correlation_credits", "occurrence_id=ANY($1)"},
          {"correlation_reservations", "occurrence_id=ANY($1)"},
          {"correlation_batches",
           "id IN (SELECT batch_id FROM correlation_reservations WHERE occurrence_id=ANY($1))"},
          {"notification_envelope_members",
           "attempt_id IN (SELECT id FROM attempts WHERE occurrence_id=ANY($1))"},
          {"oban_jobs",
           "args->>'occurrence_id' IN (SELECT id::text FROM occurrences WHERE id=ANY($1)) OR args->>'batch_id' IN (SELECT batch_id::text FROM correlation_reservations WHERE occurrence_id=ANY($1))"}
        ],
        into: %{} do
      rows =
        Repo.query!(
          "SELECT to_jsonb(t)-'collection_revision'-'collection_dirty' FROM #{table} t WHERE #{filter} ORDER BY 1",
          [ids]
        ).rows

      {table, rows}
    end
  end
end
