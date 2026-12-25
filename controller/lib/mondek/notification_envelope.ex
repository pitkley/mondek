# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEnvelope do
  @moduledoc """
  Joint admission of an exact case or coalesced interruptions.
  Reserve and debit the individual versions atomically. No separate queue,
  aggregate credit, case title or unprojected count enters this envelope.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    CaseControls,
    CorrelationCase,
    CorrelationCredit,
    CorrelationDelivery,
    Correlations,
    Maintenance,
    MonitoringLoss,
    NotificationActivation,
    NotificationProjection,
    NotificationRestrictions,
    NotificationScheduler,
    Occurrence,
    Repo
  }

  # This is only a shortlist. Recheck membership, endpoints, credits and
  # all disclosure controls for every member inside the admission transaction.
  def candidates(%Occurrence{status: "pending", projection: p} = row) do
    cond do
      row.message_version != 1 or not is_nil(row.transport_expires_at) or p["protected"] or
        p["delivery_class"] != "routine" or not is_nil(p["episode"]) ->
        []

      row.monitoring_incident_id ->
        []

      p["exact_case_eligible"] && p["purpose"] == "failure" ->
        type = if row.incident_id, do: "individual", else: "condition"

        with %{"case_id" => id} <-
               Correlations.membership(type, row.incident_id || row.condition_incident_id),
             %{batching_enabled: true} <- Repo.get(CorrelationCase, id) do
          members = CaseControls.members(id)
          individuals = for m <- members, m.incident_id, do: m.incident_id
          conditions = for m <- members, m.condition_incident_id, do: m.condition_incident_id

          peers(
            row,
            from(o in Occurrence,
              where:
                (o.incident_id in ^individuals or o.condition_incident_id in ^conditions) and
                  fragment("?->>'exact_case_eligible'='true'", o.projection)
            )
          )
        else
          _ -> []
        end

      true ->
        []
    end
  end

  # A retry may only collect members of the same previous attempt.
  # Each member still has its own job in case the case is split or held.
  def candidates(%Occurrence{monitoring_incident_id: nil, status: state} = row)
      when state in ["retrying", "delivering"] do
    for [id] <-
          Repo.query!(
            """
              SELECT o.id FROM notification_envelope_members m
              JOIN attempts a ON a.id=m.attempt_id JOIN occurrences o ON o.id=a.occurrence_id
              WHERE m.envelope_id=(
                SELECT prev.envelope_id FROM attempts last
                LEFT JOIN notification_envelope_members prev ON prev.attempt_id=last.id
                WHERE last.occurrence_id=$1 ORDER BY last.started_at DESC LIMIT 1
              ) AND o.id<>$1 AND o.status IN ('retrying','delivering')
              AND NOT EXISTS (SELECT FROM attempts newer WHERE newer.occurrence_id=o.id AND newer.started_at>a.started_at)
              ORDER BY m.position
            """,
            [Ecto.UUID.dump!(row.id)]
          ).rows,
        do: Ecto.UUID.load!(id)
  end

  def candidates(_), do: []

  defp peers(row, scope) do
    p = row.projection

    Repo.all(
      from o in scope,
        where:
          o.id != ^row.id and o.status == "pending" and is_nil(o.transport_expires_at) and
            o.message_version == 1 and o.destination == ^row.destination and
            fragment(
              "? - 'occurrence_id' = ?::jsonb",
              o.payload,
              ^Map.delete(row.payload, "occurrence_id")
            ) and
            fragment(
              "? @> ?::jsonb",
              o.projection,
              ^Map.take(
                p,
                ~w(recipient endpoint purpose destination delivery_class protected episode revision)
              )
            ) and
            is_nil(fragment("?->>'episode'", o.projection)) and
            fragment("?.held_job_id IS NULL", o) and
            fragment(
              "NOT EXISTS (SELECT FROM notification_window_members m WHERE m.occurrence_id=? AND (m.release_pending OR m.frozen OR (m.due_at IS NULL AND NOT m.case_taken)))",
              o.id
            ),
        order_by: o.id,
        limit: 31,
        select: o.id
    )
  end

  def admit(ids, prepare), do: admit(ids, prepare, false)

  def admit(ids, prepare, live) when is_list(ids) and length(ids) in 2..100 do
    Repo.transaction(fn ->
      {kind, rows} = lock!(ids, live)

      unless length(rows) >= 2 and compatible?(rows, kind), do: Repo.rollback(:incompatible)
      [first | _] = rows
      contexts = if live, do: prepare.(rows), else: Enum.map(rows, prepare)
      recipient = first.projection["recipient"]
      NotificationRestrictions.guard!([recipient])
      at = NotificationScheduler.now()

      leader = hd(ids)
      # Manual callers requested an exact set. Only automatic collection
      # may leave a newly held peer for its own job. Never omit the leader.
      admitted =
        Enum.zip(rows, contexts)
        |> Enum.flat_map(fn {row, prepared} ->
          case prepared.(at) do
            {%Occurrence{} = o, a, _bytes} ->
              [{o, a}]

            state
            when live and row.id != leader and state in [:held, :ended, :blocked, :delivered] ->
              []

            state ->
              Repo.rollback(state)
          end
        end)

      if length(admitted) < 2, do: Repo.rollback(:incompatible)
      {canonical, _} = hd(admitted)

      unless compatible?(Enum.map(admitted, &elem(&1, 0)), kind), do: Repo.rollback(:incompatible)

      members = Enum.map(admitted, fn {o, _} -> o.projection["body"] end)

      body =
        NotificationProjection.body(%{
          "kind" => kind,
          "members" => members,
          "count" => length(members)
        })

      if byte_size(body) > 262_144, do: Repo.rollback(:projection_too_large)
      digest = :crypto.hash(:sha256, body)
      id = Ecto.UUID.generate()

      encoded =
        if live do
          case Mondek.NotificationDelivery.render_group(%{canonical | id: id}, body) do
            {:ok, encoded} -> encoded
            _ -> Repo.rollback(:incompatible)
          end
        end

      links =
        Enum.with_index(admitted, fn {_, a}, position ->
          %{
            attempt_id: Ecto.UUID.dump!(a.id),
            envelope_id: Ecto.UUID.dump!(id),
            position: position,
            digest: digest
          }
        end)

      Repo.insert_all("notification_envelope_members", links)
      if kind == "exact_case", do: Mondek.NotificationCaseProbe.take!(admitted, id)

      if live,
        do: %{id: id, encoded: encoded},
        else: %{id: id, destination: first.projection["destination"], body: body}
    end)
  end

  def admit(_, _, _), do: {:error, :incompatible}

  defp compatible?([first | _] = rows, kind) do
    p = first.projection

    Enum.all?(rows, fn o ->
      member = o.projection

      member["recipient"] == p["recipient"] and member["endpoint"] == p["endpoint"] and
        member["purpose"] == p["purpose"] and
        (member["purpose"] == "failure" or
           (kind == "interruptions" and member["purpose"] == "closure" and
              member["boundary"] == p["boundary"])) and
        member["destination"] == p["destination"] and member["delivery_class"] != "immediate" and
        Map.delete(o.payload, "occurrence_id") == Map.delete(first.payload, "occurrence_id") and
        not member["protected"] and
        is_nil(member["episode"]) and member["body"]["urgency"] != "immediate" and
        (kind == "interruptions" or member["exact_case_eligible"])
    end)
  end

  defp lock!(ids, live) do
    NotificationActivation.lock!()
    Maintenance.lock!(:shared)
    Correlations.lock!(:shared)

    rows =
      Repo.all(
        from o in Occurrence, where: o.id in ^ids and not is_nil(o.projection), order_by: o.id
      )

    unless length(rows) == length(ids), do: Repo.rollback(:incompatible)
    [first | _] = rows

    kind =
      if first.monitoring_incident_id do
        unless Enum.all?(rows, &(&1.monitoring_incident_id == first.monitoring_incident_id)),
          do: Repo.rollback(:incompatible)

        MonitoringLoss.lock!()
        "interruptions"
      else
        id = CorrelationDelivery.lock_native!(first)

        unless id && Repo.get!(CorrelationCase, id).batching_enabled,
          do: Repo.rollback(:incompatible)

        scope = MapSet.new(CaseControls.members(id), &{&1.incident_id, &1.condition_incident_id})

        unless Enum.all?(rows, &({&1.incident_id, &1.condition_incident_id} in scope)),
          do: Repo.rollback(:incompatible)

        "exact_case"
      end

    # The shortlist can predate a freeze. Drop its now-owned peers before
    # looking at spent credits or deciding whether this is an envelope retry.
    rows =
      if live and kind == "exact_case",
        do: Mondek.NotificationCaseProbe.lock!(rows, hd(ids)),
        else: rows

    leader = Enum.find(rows, &(&1.id == hd(ids)))
    retry = live and kind == "exact_case" and leader.status in ["retrying", "delivering"]

    if retry and Enum.sort(ids) != Enum.sort([leader.id | candidates(leader)]),
      do: Repo.rollback(:incompatible)

    for o <- rows do
      credit = Repo.get(CorrelationCredit, o.id)

      unless credit && credit.spent < credit.limit &&
               ((retry and o.status in ["retrying", "delivering"] and
                   wait(o, NotificationScheduler.now()) == 0) or
                  (credit.epoch == 1 and credit.spent == 0 and credit.limit >= 2 and
                     o.status == "pending")),
             do: Repo.rollback(:incompatible)
    end

    {kind, rows}
  end

  # Persist the leader before I/O. If the receipt is delayed, peers must
  # respect it even after their local in-flight lease has elapsed.
  def bind!(id, job_id) do
    Repo.query!(
      "UPDATE notification_envelope_members SET leader_job_id=$2 WHERE envelope_id=$1",
      [Ecto.UUID.dump!(id), job_id]
    )
  end

  def defer!(id, seconds) do
    until = DateTime.add(NotificationScheduler.now(), max(30, seconds || 0))

    Repo.query!(
      "UPDATE notification_envelope_members SET retry_at=coalesce(retry_at,$2) WHERE envelope_id=$1",
      [Ecto.UUID.dump!(id), until]
    )
  end

  def wait(%{status: status} = row, at)
      when status in ["delivering", "retrying"] or row.message_version > 1 do
    case Repo.query!(
           """
             SELECT m.retry_at, coalesce(a.status='started' AND j.state IN ('available','scheduled','executing','retryable')
               AND j.args #>> '{receipt,group}'=m.envelope_id::text,false)
             FROM notification_envelope_members m JOIN attempts a ON a.id=m.attempt_id
             JOIN occurrences o ON o.id=a.occurrence_id LEFT JOIN oban_jobs j ON j.id=m.leader_job_id
             WHERE o.obligation_id=$1 AND m.leader_job_id IS NOT NULL
             ORDER BY a.started_at DESC LIMIT 1
           """,
           [Ecto.UUID.dump!(row.obligation_id)]
         ).rows do
      [[_, true]] ->
        1

      [[%NaiveDateTime{} = until, _]] ->
        max(0, ceil(NaiveDateTime.diff(until, DateTime.to_naive(at), :microsecond) / 1_000_000))

      _ ->
        0
    end
  end

  def wait(_, _), do: 0

  def finish(id, result, finish) when result in [:accepted, :failed] do
    Repo.transaction(fn ->
      NotificationActivation.lock!()
      Maintenance.lock!(:shared)
      Correlations.lock!(:shared)

      rows =
        Repo.all(
          from a in Attempt,
            join: m in "notification_envelope_members",
            on: m.attempt_id == a.id,
            join: o in Occurrence,
            on: a.occurrence_id == o.id,
            where: m.envelope_id == ^Ecto.UUID.dump!(id),
            order_by: o.id,
            select: {a.id, o}
        )

      if rows == [], do: Repo.rollback(:unknown_envelope)

      if elem(hd(rows), 1).monitoring_incident_id do
        MonitoringLoss.lock!()
      else
        CaseControls.lock_owners!(
          for {_, o} <- rows,
              do: %{
                "type" => if(o.incident_id, do: "individual", else: "condition"),
                "id" => o.incident_id || o.condition_incident_id
              }
        )
      end

      at = NotificationScheduler.now()

      for {attempt, o} <- rows do
        row = Repo.one!(from m in Occurrence, where: m.id == ^o.id, lock: "FOR UPDATE")
        finish.(%{row: row, at: at}, attempt, result)
      end

      :ok
    end)
  end
end
