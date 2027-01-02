# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationCollectionChecks do
  @moduledoc """
  Set loader for individual openings, closures and their frozen retries. Project compilation is outside
  the transaction. Only immutable revisions may be shared across members.
  """
  import Ecto.Query

  require Mondek.Repo

  alias Mondek.{
    Assignment,
    Incident,
    Maintenance,
    NotificationActivation,
    NotificationDecisionControls,
    NotificationPolicy,
    NotificationQualification,
    NotificationRestrictions,
    Occurrence,
    Repo,
    ResultStream
  }

  def prepare(ids) do
    active = NotificationPolicy.active_revision!()

    # The permit is only a local scheduling hint. Re-read the current
    # assignments under the existing gates in lock_subset! before dispatch.
    {rows, owners} =
      Repo.all(
        from o in Occurrence,
          join: i in Incident,
          on: i.id == o.incident_id,
          where: o.id in ^ids,
          select: {{o.id, o.incident_id, o.projection}, i.assignment_id}
      )
      |> Enum.unzip()

    revisions = Enum.uniq([active | Enum.map(rows, fn {_, _, p} -> p["revision"] end)])

    projects =
      Map.new(revisions, &{&1, NotificationPolicy.compiled!(&1)})

    %{active: active, projects: projects, rows: rows, owners: MapSet.new(owners)}
  end

  # Project the common unheld case before taking any owner locks. Re-read
  # evidence and reconstruct eligibility and denials under lock, even on a hit.
  def prepare_failures(prepared) do
    events =
      for {_, _, %{"purpose" => "failure"} = p} <- prepared.rows, do: Ecto.UUID.dump!(p["event"])

    sources = evidence_for(events)
    file = Application.get_env(:mondek, :notification_destinations)
    endpoints = if is_map(file), do: NotificationActivation.endpoint_identities(file), else: %{}
    {current, active} = prepared.projects[prepared.active]

    failures =
      for {id, _, %{"purpose" => "failure"} = p} <- prepared.rows,
          evidence = sources[p["event"]],
          into: %{} do
        {pinned, project} = prepared.projects[p["revision"]]

        facts =
          for fact <- evidence["facts"] do
            update_in(fact["supporters"], fn supporters ->
              Enum.map(supporters, &Map.merge(&1, %{"eligible" => true, "denied" => []}))
            end)
          end

        {id,
         NotificationQualification.prepare_failure(
           %{projection: p},
           %{evidence | "facts" => facts},
           project,
           active,
           available(pinned, current, endpoints)
         )}
      end

    Map.put(prepared, :failures, failures)
  end

  defp evidence_for([]), do: %{}

  defp evidence_for(events) do
    Repo.cached_query!(
      "SELECT event_id::text,evidence FROM notification_decision_work WHERE event_id=ANY($1) AND kind='individual'",
      [events]
    ).rows
    |> Map.new(fn [id, e] -> {id, e} end)
  end

  defp available(pinned, current, endpoints) do
    for {name, key} <- pinned.endpoints,
        current && current.endpoints[name] == key && endpoints[name] == key,
        into: MapSet.new(),
        do: name
  end

  def budget!(deadline) do
    remaining = div(deadline - System.monotonic_time(:microsecond), 1000)
    if remaining < 1, do: Repo.rollback(:budget)

    Repo.cached_query!(
      "SELECT set_config('statement_timeout',$1,true),set_config('lock_timeout',$1,true)",
      ["#{remaining}ms"]
    )
  end

  def lock_subset!(prepared, phase \\ :collect) do
    NotificationActivation.lock!()
    if prepared.active != NotificationPolicy.active_revision!(), do: Repo.rollback(:stale_policy)
    Maintenance.lock!(:shared)
    Mondek.Correlations.lock!(:shared)
    incidents = Enum.map(prepared.rows, &elem(&1, 1))

    assignments =
      Repo.all(from i in Incident, where: i.id in ^incidents, select: {i.id, i.assignment_id})
      |> Map.new()

    owners = Map.values(assignments) |> Enum.uniq()
    deadline = System.monotonic_time(:microsecond) + 50_000
    budget!(deadline)

    if phase != :collect,
      do:
        :telemetry.execute([:mondek, :burst, :locking], %{at: System.monotonic_time()}, %{
          phase: phase
        })

    locked =
      Repo.all(
        from a in Assignment,
          where: a.id in ^owners,
          select: struct(a, [:id, :retired_at, :source_id, :source_key]),
          order_by: a.id,
          lock: "FOR UPDATE SKIP LOCKED"
      )

    budget!(deadline)
    available = Map.new(locked, &{&1.id, &1})

    selected =
      Enum.filter(prepared.rows, fn {_, id, _} ->
        Map.has_key?(available, Map.fetch!(assignments, id))
      end)

    incidents = Enum.map(selected, &elem(&1, 1))

    memberships =
      Repo.all(
        from m in Mondek.CorrelationMembership,
          where: m.incident_id in ^incidents and is_nil(m.ended_at),
          select: {m.incident_id, m.case_id}
      )
      |> Map.new()

    cases = Map.values(memberships) |> Enum.uniq()

    budget!(deadline)

    if cases != [] do
      Repo.all(
        from c in Mondek.CorrelationCase,
          where: c.id in ^cases,
          order_by: c.id,
          select: c.id,
          lock: "FOR SHARE"
      )

      budget!(deadline)
    end

    {%{prepared | rows: selected}, {available, memberships}, deadline}
  end

  def evaluate!(prepared, {owners, memberships}, deadline, retry? \\ false) do
    ids = Enum.map(prepared.rows, &elem(&1, 0))
    rows = Repo.all(from o in Occurrence, where: o.id in ^ids, order_by: o.id, lock: "FOR UPDATE")

    if Enum.sort(prepared.rows) !== Enum.map(rows, &{&1.id, &1.incident_id, &1.projection}),
      do: Repo.rollback(:stale_member)

    budget!(deadline)
    events = Enum.map(rows, &Ecto.UUID.dump!(&1.projection["event"]))

    sources = evidence_for(events)

    recipients =
      if Enum.any?(rows, & &1.projection["choice_id"]) do
        prepared.projects
        |> Map.values()
        |> Enum.flat_map(fn {_, project} ->
          if project, do: Map.keys(project.recipients), else: []
        end)
        |> Enum.uniq()
      else
        Enum.uniq(Enum.map(rows, & &1.projection["recipient"]))
      end

    incident_ids = Enum.map(rows, & &1.incident_id)

    budget!(deadline)

    incidents =
      Repo.all(
        from i in Incident,
          join: s in ResultStream,
          on: s.id == i.stream_id,
          where: i.id in ^incident_ids,
          select:
            {struct(i, [
               :id,
               :assignment_id,
               :stream_id,
               :environment,
               :status,
               :attention_revision,
               :acknowledged_until,
               :acknowledgement_mode
             ]), struct(s, [:id, :retired_at, :flap_delivery, :target])}
      )
      |> Map.new(fn {i, s} -> {i.id, {i, s}} end)

    budget!(deadline)
    NotificationRestrictions.guard!(recipients)

    if System.monotonic_time(:microsecond) >= deadline, do: Repo.rollback(:budget)

    [[at, _, _]] =
      Repo.cached_query!(
        "SELECT clock_timestamp(), set_config('statement_timeout',NULL,true),set_config('lock_timeout','60ms',true)"
      ).rows

    denied = NotificationRestrictions.by_scope(recipients)
    parents = for {_, {i, _}} <- incidents, do: {i, Map.fetch!(owners, i.assignment_id)}

    windows =
      Maintenance.active_for_many(
        parents,
        at,
        Map.new(incidents, fn {_, {_, s}} -> {s.id, s} end)
      )

    case_holds =
      Map.values(memberships)
      |> Enum.uniq()
      |> Map.new(&{&1, NotificationDecisionControls.case_holds(&1, at)})

    file = Application.get_env(:mondek, :notification_destinations)
    endpoints = if is_map(file), do: NotificationActivation.endpoint_identities(file), else: %{}
    {current, active} = prepared.projects[prepared.active]
    legacy = legacy_attempts(ids)
    coverage = if map_size(memberships) == 0, do: %{}, else: Mondek.CaseCoverage.load(rows)

    for o <- rows do
      p = o.projection
      {pinned, project} = Map.fetch!(prepared.projects, p["revision"])
      {incident, stream} = Map.fetch!(incidents, o.incident_id)
      native = {stream, Map.fetch!(owners, incident.assignment_id)}

      {event, evidence, _} =
        NotificationQualification.collection_evidence(native, o, Map.fetch!(sources, p["event"]))

      unless evidence["incident_id"] == incident.id and
               evidence["assignment_id"] == incident.assignment_id,
             do: Repo.rollback(:stale_member)

      {facts, gates, done} =
        NotificationDecisionControls.loaded_individual(
          native,
          incident,
          {windows[incident.id], Map.get(case_holds, memberships[incident.id], [])},
          evidence,
          at,
          denied
        )

      available = available(pinned, current, endpoints)

      fields = %{
        row: o,
        id: event,
        current: current,
        endpoints: endpoints,
        prepared_failure: get_in(prepared, [:failures, o.id]),
        burst_retry: retry?,
        kind: "individual",
        at: at,
        active: active,
        project: project,
        pinned: pinned,
        available: available,
        denied: denied,
        done: done,
        evidence: %{evidence | "facts" => facts},
        coverage: coverage,
        gates: gates,
        restored: MapSet.new(),
        terminal:
          incident.status == "closed" or not is_nil(stream.retired_at) or
            not is_nil(elem(native, 1).retired_at),
        legacy_attempt: MapSet.member?(legacy, o.id)
      }

      fields = if event == p["event"], do: fields, else: Map.delete(fields, :legacy_attempt)
      NotificationQualification.collection_decision(fields)
    end
  end

  # Same endpoint alias and attention boundary as the legacy check during
  # staging. Include ambiguous attempts and historical correlation batches.
  @doc false
  def legacy_attempts(ids) do
    Repo.cached_query!(
      """
      SELECT DISTINCT o.id::text FROM occurrences o
      JOIN notification_obligations n ON n.owner_id=o.incident_id AND n.owner_kind='individual'
      JOIN occurrences l ON l.obligation_id=n.id AND l.projection IS NULL
      WHERE o.id=ANY($1) AND l.attention_revision=o.attention_revision
        AND l.kind NOT IN ('resolved','flapping_recovery')
        AND (n.destination_identity=o.projection->>'endpoint' OR EXISTS (
          SELECT FROM notification_endpoint_aliases x JOIN notification_endpoint_aliases y USING(identity)
          WHERE x.destination_identity=n.destination_identity AND y.destination_identity=o.projection->>'endpoint'))
        AND (EXISTS(SELECT FROM attempts WHERE occurrence_id=l.id) OR EXISTS (
          SELECT FROM correlation_reservations r JOIN correlation_attempts t USING(batch_id)
          WHERE r.occurrence_id=l.id AND t.kind='failure'))
      """,
      [Enum.map(ids, &Ecto.UUID.dump!/1)]
    ).rows
    |> MapSet.new(&hd/1)
  end
end
