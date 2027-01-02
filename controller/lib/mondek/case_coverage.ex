# Copyright 2027 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.CaseCoverage do
  @moduledoc """
  A rule-created membership may carry proof of prior parent delivery.
  Freeze only accepted messages, never their possibly newer successors.
  A hold grants no credit, attempt, acknowledgement or recovery obligation.
  """
  import Ecto.Query

  alias Mondek.{
    Attempt,
    CaseControls,
    CorrelationAutomationRule,
    CorrelationBatch,
    CorrelationMembership,
    CorrelationReservation,
    Incident,
    Monitoring,
    ConditionIncident,
    CorrelationAttempt,
    NotificationOwnership,
    Occurrence,
    Repo
  }

  def capture(subject, parent, membership, rules, at) do
    seconds = Enum.min(Enum.map(rules, & &1["coverage_seconds"]))
    child = CaseControls.episode(subject)
    upstream = CaseControls.episode(parent)

    if seconds > 0 and live?(upstream) and live?(child) do
      field = if parent["type"] == "individual", do: :incident_id, else: :condition_incident_id
      since = DateTime.add(at, -seconds)

      messages =
        from o in Occurrence,
          where: field(o, ^field) == ^parent["id"] and o.kind in ["firing", "update"]

      direct =
        from o in messages,
          join: a in Attempt,
          on: a.occurrence_id == o.id,
          where: a.status == "accepted" and a.finished_at <= ^child.opened_at,
          select: %{
            obligation: o.obligation_id,
            occurrence: o.id,
            time: a.finished_at,
            receipt: a.id,
            batch: false
          }

      accepted =
        if membership do
          exact =
            from o in messages,
              join: r in CorrelationReservation,
              on: r.occurrence_id == o.id,
              join: b in CorrelationBatch,
              on: b.id == r.batch_id,
              where:
                r.membership_id == ^membership.id and r.status == "accepted" and
                  b.status == "accepted" and b.accepted_at <= ^child.opened_at,
              select: %{
                obligation: o.obligation_id,
                occurrence: o.id,
                time: b.accepted_at,
                receipt: b.id,
                batch: true
              }

          union_all(direct, ^exact)
        else
          direct
        end

      # Pick the first acceptance before filtering by age or revision. A
      # delayed duplicate success must never extend an expired obligation.
      first =
        from a in subquery(accepted),
          distinct: a.obligation,
          order_by: [a.obligation, a.time, a.receipt]

      rows =
        Repo.all(
          from a in subquery(first),
            join: o in Occurrence,
            on: o.id == a.occurrence,
            where: a.time > ^since and o.attention_revision == ^upstream.attention_revision,
            order_by: [a.time, a.receipt],
            limit: 100,
            select: {o, a.time, a.receipt, a.batch}
        )

      receipts =
        for {o, time, id, batch} <- rows,
            scope = scope(o),
            do:
              Map.merge(scope, %{
                "receipt" => id,
                "via" => if(batch, do: "batch", else: "attempt"),
                "occurrence" => o.id,
                "accepted_at" => Monitoring.iso(time),
                "expires_at" => Monitoring.iso(DateTime.add(time, seconds))
              })

      if receipts != [] do
        %{
          "parent" => parent,
          "parent_revision" => upstream.attention_revision,
          "child_revision" => child.attention_revision,
          "rules" => Map.new(rules, &{&1["id"], &1["revision"]}),
          "receipts" => receipts
        }
      end
    end
  end

  defp live?(row), do: row.status == "open" and not Incident.provisional_recovery?(row)

  defp scope(%{projection: nil, payload: payload} = o) do
    health =
      case payload["requested_fact"] do
        %{"kind" => "severity", "key" => level} -> level
        nil -> payload["health"]
        _ -> nil
      end

    if health in ~w(WARN CRIT) and is_nil(payload["flapping"]) do
      key = [NotificationOwnership.key(o), get_in(payload, ["email", "destination_id"])]
      proof(key, health, CaseControls.keys(payload["impacts"]))
    end
  end

  defp scope(%{projection: %{"purpose" => "failure", "manifest" => m} = p}) do
    key = Enum.map(~w(recipient destination endpoint delivery_class), &p[&1])

    if Enum.all?(key, &is_binary/1) and m["health"] in ~w(WARN CRIT) and is_nil(m["flap_event"]) and
         is_nil(p["choice_id"]) do
      proof(key, m["health"], m["impacts"])
    end
  end

  defp scope(_), do: nil

  defp proof(key, health, impacts),
    do: %{
      "route" => Base.encode16(:crypto.hash(:sha256, Jason.encode!(key))),
      "health" => health,
      "impacts" => impacts
    }

  def hold(o, at), do: hold(o, at, :load)

  def hold(%{kind: "firing", status: "pending", transport_expires_at: nil} = o, at, loaded) do
    with false <- (o.projection || %{})["protected"] == true,
         nil <- (o.projection || %{})["released_by"],
         %{} = target <- scope(o),
         {coverage, parent, child} <- evidence(o, loaded),
         %{} = receipt <- Enum.find(coverage["receipts"], &matches?(&1, target, at)),
         true <- live?(parent) and parent.attention_revision == coverage["parent_revision"],
         true <- live?(child) and child.attention_revision == coverage["child_revision"],
         true <- o.attention_revision == child.attention_revision,
         true <- CaseControls.severity(child.health) <= CaseControls.severity(receipt["health"]),
         true <- CaseControls.keys(child.impacts) -- receipt["impacts"] == [] do
      {:ok, until, _} = DateTime.from_iso8601(receipt["expires_at"])

      %{
        until: until,
        parent: coverage["parent"],
        occurrence: receipt["occurrence"],
        receipt: receipt["receipt"],
        via: receipt["via"],
        accepted_at: receipt["accepted_at"],
        recipient: (o.projection || %{})["recipient"] || "native"
      }
    else
      _ -> nil
    end
  end

  def hold(_, _, _), do: nil

  def public(hold) do
    hold
    |> Map.put(:until, Monitoring.iso(hold.until))
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
  end

  defp evidence(o, :load), do: load([o])[o.id]
  defp evidence(o, loaded), do: loaded[o.id]

  # Use one set of reads per collection page. Never take a sibling owner
  # lock in admission. A concurrent recovery is picked up by the next check.
  def load(rows) do
    ids = for %{kind: "firing", status: "pending", id: id} <- rows, do: id

    proofs =
      Repo.all(
        from o in Occurrence,
          as: :notice,
          join: m in CorrelationMembership,
          on:
            m.incident_id == o.incident_id or m.condition_incident_id == o.condition_incident_id,
          where: o.id in ^ids and is_nil(m.ended_at) and not is_nil(m.coverage),
          # A replacement inherits the entire obligation's delivery history.
          where:
            not exists(
              from v in Occurrence,
                join: a in Attempt,
                on: a.occurrence_id == v.id,
                where: v.obligation_id == parent_as(:notice).obligation_id
            ),
          where:
            not exists(
              from v in Occurrence,
                join: r in CorrelationReservation,
                on: r.occurrence_id == v.id,
                join: a in CorrelationAttempt,
                on: a.batch_id == r.batch_id,
                where: v.obligation_id == parent_as(:notice).obligation_id and a.kind == "failure"
            ),
          select: {o.id, m.coverage, map(m, [:incident_id, :condition_incident_id])}
      )

    validate(proofs)
  end

  defp validate([]), do: %{}

  defp validate(proofs) do
    ids = Enum.flat_map(proofs, fn {_, c, _} -> Map.keys(c["rules"]) end) |> Enum.uniq()

    rules =
      Map.new(
        Repo.all(
          from r in CorrelationAutomationRule,
            where: r.enabled and r.id in ^ids,
            select: {r.id, r.revision}
        )
      )

    refs = Enum.flat_map(proofs, fn {_, c, m} -> [c["parent"], CaseControls.ref(m)] end)

    episodes =
      for {type, schema} <- [{"individual", Incident}, {"condition", ConditionIncident}],
          ids = for(%{"type" => ^type, "id" => id} <- refs, do: id),
          ids != [],
          row <- Repo.all(from e in schema, where: e.id in ^ids),
          into: %{},
          do: {%{"type" => type, "id" => row.id}, row}

    for {id, c, m} <- proofs,
        Enum.all?(c["rules"], fn {key, rev} -> rules[key] == rev end),
        parent = episodes[c["parent"]],
        child = episodes[CaseControls.ref(m)],
        into: %{},
        do: {id, {c, parent, child}}
  end

  defp matches?(r, target, at) do
    {:ok, until, _} = DateTime.from_iso8601(r["expires_at"])

    r["route"] == target["route"] and DateTime.before?(at, until) and
      CaseControls.severity(target["health"]) <= CaseControls.severity(r["health"]) and
      target["impacts"] -- r["impacts"] == []
  end

  # Bound rechecks for cross-owner changes without acquiring a sibling's
  # notification locks from a parent measurement transaction.
  def due(hold, at), do: Enum.min([hold.until, DateTime.add(at, 5)], DateTime)
end
