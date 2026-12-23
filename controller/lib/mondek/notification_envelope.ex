# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationEnvelope do
  @moduledoc """
  Manual qualification of an exact case or coalesced interruptions.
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

  def admit(ids, prepare) when is_list(ids) and length(ids) in 2..100 do
    Repo.transaction(fn ->
      {kind, rows} = lock!(ids)
      unless compatible?(rows, kind), do: Repo.rollback(:incompatible)
      [first | _] = rows
      contexts = Enum.map(rows, prepare)
      recipient = first.projection["recipient"]
      NotificationRestrictions.guard!([recipient])
      at = NotificationScheduler.now()

      admitted =
        for prepared <- contexts do
          case prepared.(at) do
            {%Occurrence{} = o, a, _bytes} -> {o, a}
            state -> Repo.rollback(state)
          end
        end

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
      %{id: id, destination: first.projection["destination"], body: body}
    end)
  end

  def admit(_, _), do: {:error, :incompatible}

  defp compatible?([first | _] = rows, kind) do
    p = first.projection

    Enum.all?(rows, fn o ->
      member = o.projection

      member["recipient"] == p["recipient"] and member["endpoint"] == p["endpoint"] and
        member["purpose"] == "failure" and not member["protected"] and
        is_nil(member["episode"]) and member["body"]["urgency"] != "immediate" and
        (kind == "interruptions" or member["exact_case_eligible"])
    end)
  end

  defp lock!(ids) do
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

    for o <- rows do
      credit = Repo.get(CorrelationCredit, o.id)

      unless credit && credit.spent == 0 && credit.limit >= 2 && o.status == "pending",
        do: Repo.rollback(:incompatible)
    end

    {kind, rows}
  end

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
