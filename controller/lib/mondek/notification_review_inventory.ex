# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationReviewInventory do
  @moduledoc "Bounded, read-only snapshot for an operator's notification project preview."
  import Ecto.Query

  alias Mondek.{
    Assignment,
    CorrelationMembership,
    CoverageDeclaration,
    Incident,
    Monitoring,
    MonitoringIncident,
    Occurrence,
    Repo,
    ResultStream,
    SourceInventory
  }

  @limit 5000
  @work_page 10

  def read(page) do
    Mondek.Investigation.read(fn ->
      at = Monitoring.now()

      unless Mondek.NotificationActivation.current?(),
        do: Repo.rollback(:stale_notification_config)

      outputs = health()
      scopes = outputs ++ losses(outputs)
      if length(scopes) > @limit, do: raise(ArgumentError, "Preview supports at most 5000 scopes")

      %{
        scopes: Enum.sort_by(scopes, & &1.id),
        work: work(page, at),
        generation:
          Repo.query!("SELECT generation, file_revision FROM notification_activation").rows
      }
    end)
  end

  defp health do
    rows =
      Repo.all(
        from s in ResultStream,
          join: a in Assignment,
          on: a.id == s.assignment_id,
          left_join: i in Incident,
          on: i.stream_id == s.id and i.status == "open",
          left_join: m in CorrelationMembership,
          on:
            is_nil(m.ended_at) and
              (m.incident_id == i.id or m.condition_incident_id == i.condition_incident_id),
          where: is_nil(s.retired_at) and is_nil(a.retired_at),
          limit: ^(@limit + 1),
          select:
            {s.id, a.runner_id, a.source_id, a.source_key, s.result_key, s.environment, s.target,
             s.condition, a.source_revision, a.desired_generation, i.id, i.condition_incident_id,
             i.health, i.impacts, i.attention_revision, i.acknowledgement_revision, m.case_id}
      )

    for {stream, runner, source, check, output, environment, target, condition, revision,
         generation, incident, group, health, impacts, attention, ack, case_id} <- rows do
      selector = %{
        "kind" => "health",
        "runner_id" => runner,
        "source_id" => source,
        "check_key" => check,
        "output_key" => output,
        "environment" => environment,
        "target_kind" => target["kind"],
        "target_key" => target["key"],
        "condition_namespace" => condition["namespace"],
        "condition_key" => condition["key"]
      }

      %{
        id: "output:" <> stream,
        selector: selector,
        revision: {revision, generation, attention, ack},
        impacts: Enum.map(impacts || [], & &1["key"]) |> Enum.sort(),
        open:
          if(incident,
            do: %{
              incident_id: incident,
              condition_incident_id: group,
              health: health,
              case_id: case_id
            }
          )
      }
    end
  end

  defp losses(outputs) do
    runners =
      outputs
      |> Enum.map(& &1.selector["runner_id"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    sources =
      Repo.all(
        from d in CoverageDeclaration,
          join: p in SourceInventory,
          on: p.id == d.source_inventory_id,
          where: d.scope_resolved and is_nil(p.retired_at) and is_nil(p.resume_after_revision),
          distinct: true,
          select: d.source_id,
          limit: ^(@limit + 1)
      )

    open =
      Repo.all(
        from i in MonitoringIncident,
          where: i.status == "open",
          select: {i.scope_key, {i.id, i.attention_revision, i.acknowledgement_revision}},
          limit: ^(@limit + 1)
      )
      |> Map.new()

    scopes =
      Enum.map(runners, &{"runner", "runner_id", &1}) ++
        Enum.map(sources, &{"coverage", "coverage_source_id", &1})

    for {kind, key, value} <- scopes do
      id = kind <> ":" <> value

      %{
        id: id,
        selector: %{"kind" => kind, key => value},
        impacts: [],
        revision: open[id],
        open: if(open[id], do: %{monitoring_incident_id: elem(open[id], 0)})
      }
    end
  end

  defp work(page, at) do
    query = from o in Occurrence, where: o.status in ~w(pending retrying delivering exhausted)

    rows =
      Repo.all(
        from o in query,
          order_by: [asc: o.inserted_at, asc: o.id],
          offset: ^((page - 1) * @work_page),
          limit: @work_page
      )

    items =
      Monitoring.inspect_occurrences(rows, at, :without_events)
      |> Enum.map(
        &Map.take(
          &1,
          ~w(id incident_id condition_incident_id monitoring_incident_id
        obligation_id destination_id status kind gates gated_until next_retry_at attempt_count transport_expires_at)
        )
      )

    %{page: page, page_size: @work_page, total: Repo.aggregate(query, :count), items: items}
  end
end
