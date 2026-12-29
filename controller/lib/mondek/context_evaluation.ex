# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.ContextEvaluation do
  @moduledoc """
  Local inspection of typed evidence for a frozen notification event.

  The event pins both membership and the maximum disclosure scope. Rechecking
  uses the original contribution IDs, so a returning observer cannot fill a
  gap. Delivery controls, including acknowledgement, have no bearing on facts.
  This read-only preview cannot authorize dispatch or a provider request.
  """
  import Ecto.Query

  alias Mondek.{
    Assignment,
    ConditionFact,
    ConditionIncident,
    ContextEvidence,
    Incident,
    NotificationDecision,
    NotificationPolicy,
    NotificationRestrictions,
    Repo,
    ResultStream
  }

  @doc "Evaluate one event in a single consistent inspection snapshot."
  def preview(event_id, recipients, required, optional, now) do
    if Repo.in_transaction?() do
      inspect_event(event_id, recipients, required, optional, now)
    else
      {:ok, evaluations} =
        Repo.transaction(fn ->
          Repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
          inspect_event(event_id, recipients, required, optional, now)
        end)

      evaluations
    end
  end

  defp inspect_event(event_id, recipients, required, optional, now) do
    case Repo.query!(
           """
           SELECT kind, owner_id::text, evidence FROM notification_decision_work
           WHERE event_id=$1 AND kind IN ('condition', 'individual')
           """,
           [Ecto.UUID.dump!(event_id)]
         ).rows do
      [[kind, owner, evidence]] ->
        evaluate_event(kind, owner, evidence, recipients, required, optional, now)

      [] ->
        []
    end
  end

  defp evaluate_event(kind, owner, evidence, recipients, required, optional, now) do
    facts = evidence["facts"]
    grants = evidence["context_grants"] || %{}
    {_, project} = NotificationPolicy.compiled!(NotificationPolicy.active_revision!())
    denied = NotificationRestrictions.by_scope(recipients)

    supporters =
      facts
      |> Enum.flat_map(& &1["supporters"])
      |> Enum.uniq_by(& &1["id"])

    streams = Enum.map(supporters, &stream_id/1)
    contributions = contributions(supporters)

    evidence_by_key =
      ContextEvidence.current(streams, now) |> Map.new(&{{&1.stream_id, &1.key}, &1})

    closed = closed?(kind, owner, evidence, contributions)

    for fact <- facts do
      pins =
        fact["supporters"]
        |> Enum.uniq_by(& &1["id"])
        |> Enum.filter(fn s -> Enum.all?(recipients, &(&1 in Map.get(grants, s["id"], []))) end)

      status =
        cond do
          closed.(fact) ->
            %{status: :closed, values: %{}}

          recipients == [] or pins == [] or
              not Enum.all?(pins, &authorized?(&1, project, recipients, denied)) ->
            %{status: :unauthorized, values: %{}}

          true ->
            evaluate(
              pins,
              current_support(kind, fact, contributions),
              evidence_by_key,
              required,
              optional,
              now
            )
        end

      Map.put(status, :fact_id, fact["id"])
    end
  end

  # An incident can stay open after ceasing to support one shared fact.
  # Only a measured recovery permits reduction over fewer contributions.
  defp current_support("individual", _, contributions), do: contributions

  defp current_support("condition", fact, contributions) do
    Map.filter(contributions, fn {_, i} ->
      i.status == "closed" or supports?(fact, i)
    end)
  end

  @doc "Check one shared fact independently of other facts linked to this incident."
  def supports?(%{"impact_key" => key}, %{impacts: impacts})
      when not is_nil(key) and is_list(impacts),
      do: Enum.any?(impacts, &(&1["key"] == key))

  def supports?(fact, %{health: health}) when is_binary(health),
    do: is_nil(fact["impact_key"]) and health == fact["severity"]

  def supports?(_, _), do: false

  @doc false
  def contributions(supporters) do
    ids = supporters |> Enum.map(& &1["incident_id"]) |> Enum.reject(&is_nil/1)

    Repo.all(
      from i in Incident,
        join: s in ResultStream,
        on: i.stream_id == s.id,
        join: a in Assignment,
        on: s.assignment_id == a.id,
        where: i.id in ^ids,
        select:
          {i.id,
           %{
             stream_id: s.id,
             generation: a.authorized_generation,
             retired: not is_nil(s.retired_at) or not is_nil(a.retired_at),
             health: i.health,
             impacts: i.impacts,
             status: i.status,
             closure_reason: i.closure_reason
           }}
    )
    |> Map.new()
  end

  defp closed?("individual", _, evidence, contributions) do
    closed = get_in(contributions, [evidence["incident_id"], :status]) != "open"
    fn _ -> closed end
  end

  defp closed?("condition", owner, _, _) do
    active =
      Repo.all(
        from f in ConditionFact,
          join: g in ConditionIncident,
          on: f.condition_incident_id == g.id,
          where: g.id == ^owner and g.status == "open" and is_nil(f.ended_at),
          select: f.id
      )
      |> MapSet.new()

    fn fact -> fact["id"] not in active end
  end

  defp authorized?(_, nil, _, _), do: false

  defp authorized?(pin, project, recipients, denied) do
    allowed = NotificationDecision.recipients(project, pin["selector"])
    scope = NotificationRestrictions.scope_key(pin["id"], pin["selector"])
    blocked = Map.get(denied, "*", []) ++ Map.get(denied, scope, [])
    Enum.all?(recipients, &(&1 in allowed and &1 not in blocked))
  end

  @doc "Remove only measured recoveries before reducing pinned evidence."
  def remaining(pins, contributions) do
    Enum.reject(pins, fn pin ->
      match?(
        %{status: "closed", closure_reason: "measured_recovery"},
        contributions[pin["incident_id"]]
      )
    end)
  end

  @doc """
  Pure reduction over already-authorized supporters and their current rows.
  Until project mappings exist, only identical declared codes can agree.
  """
  def evaluate(pins, contributions, evidence_by_key, required, optional, now) do
    remaining = remaining(pins, contributions)

    values =
      for key <- Enum.uniq(required ++ optional),
          value = unanimous(remaining, contributions, evidence_by_key, key, now),
          into: %{},
          do: {key, value}

    if Enum.all?(required, &Map.has_key?(values, &1)),
      do: %{status: :ready, values: values},
      else: %{status: :fallback, values: %{}}
  end

  defp unanimous(pins, contributions, evidence, key, now) do
    Enum.reduce_while(pins, nil, fn pin, prior ->
      stream = stream_id(pin)
      generation = pin["context_generation"]
      fingerprint = pin["context_fingerprint"]

      with %{stream_id: ^stream, status: "open", retired: false, generation: ^generation} <-
             contributions[pin["incident_id"]],
           %{
             generation: ^generation,
             schema_fingerprint: ^fingerprint,
             value: code,
             expires_at: %DateTime{} = until
           }
           when is_binary(code) and is_binary(fingerprint) <-
             evidence[{stream, key}],
           :gt <- DateTime.compare(until, now),
           true <- is_nil(prior) or prior.value == code do
        if prior && DateTime.before?(prior.expires_at, until),
          do: {:cont, prior},
          else: {:cont, %{value: code, expires_at: until}}
      else
        _ -> {:halt, nil}
      end
    end)
  end

  defp stream_id(%{"id" => "output:" <> id}), do: id
end
