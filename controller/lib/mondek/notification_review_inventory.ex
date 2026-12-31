# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationReviewInventory do
  @moduledoc "Bounded, read-only snapshot for an operator's notification project preview."
  import Ecto.Query
  require Mondek.NotificationUrgency
  require Mondek.ContextEvidence

  alias Mondek.{
    Assignment,
    Configuration,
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

  def read(page, context_page \\ nil, project \\ nil) do
    Mondek.Investigation.read(fn ->
      at = Monitoring.now()

      unless Mondek.NotificationActivation.current?(),
        do: Repo.rollback(:stale_notification_config)

      boundary(true)
      |> Map.put(:work, work(page, at))
      |> include_context(context_page)
      |> include_restrictions(project)
      |> include_schemas(project)
    end)
  end

  @doc false
  def delegation_boundary(project),
    do: boundary() |> include_restrictions(project) |> include_schemas(project)

  # Keep the extra schema read off the ordinary routing and activation paths.
  defp include_schemas(inventory, %{choice_groups: _}) do
    rows =
      Repo.all(
        from s in ResultStream,
          join: a in Assignment,
          on: a.id == s.assignment_id,
          left_join: d in Configuration,
          on: d.assignment_id == a.id and d.generation == a.desired_generation,
          left_join: c in Configuration,
          on:
            c.assignment_id == a.id and c.generation == a.authorized_generation and
              a.authorized_generation >= s.admission_generation,
          where: is_nil(s.retired_at) and is_nil(a.retired_at),
          select:
            {s.id, Mondek.ContextEvidence.context_schema(c.definition, s.result_key),
             Mondek.ContextEvidence.context_schema(d.definition, s.result_key)}
      )

    schemas =
      Map.new(rows, fn {id, current, desired} -> {"output:" <> id, {current, desired}} end)

    update_in(inventory.scopes, fn scopes ->
      Enum.map(scopes, &Map.put(&1, :schemas, schemas[&1.id]))
    end)
  end

  defp include_schemas(inventory, _), do: inventory

  defp include_restrictions(inventory, %{choice_groups: _} = project) do
    denied = Mondek.NotificationRestrictions.by_scope(Map.keys(project.recipients))

    update_in(inventory.scopes, fn scopes ->
      for scope <- scopes do
        key = Mondek.NotificationRestrictions.scope_key(scope.id, scope.selector)
        Map.put(scope, :denied, Map.get(denied, "*", []) ++ Map.get(denied, key, []))
      end
    end)
  end

  defp include_restrictions(inventory, _), do: inventory

  # Only the operator's visible page needs expiry data. Keep volatile values
  # out of the signed policy boundary, capacity checks and receiver actions.
  defp include_context(inventory, nil), do: inventory

  defp include_context(inventory, page) do
    ids =
      for %{id: "output:" <> id} <- Mondek.NotificationRoutingPreview.page(inventory.scopes, page),
          do: id

    rows = Mondek.ContextEvidence.current(ids, Mondek.ContextEvidence.now!())
    by_output = Enum.group_by(rows, &{"output:" <> &1.stream_id, &1.generation})

    update_in(inventory.scopes, fn scopes ->
      Enum.map(scopes, fn scope ->
        key = {scope.id, get_in(scope, [:source_urgency, :authorized_generation])}

        case by_output[key] do
          nil ->
            scope

          fields ->
            details =
              fields
              |> Enum.sort_by(& &1.key)
              |> Enum.map(fn field ->
                %{
                  key: field.key,
                  status: if(field.value, do: "current", else: "unknown"),
                  expires_at: if(field.value, do: field.expires_at)
                }
              end)

            Map.put(scope, :context_validity, details)
        end
      end)
    end)
  end

  def routing_health do
    Mondek.Investigation.read(fn ->
      unless Mondek.NotificationActivation.current?(),
        do: Repo.rollback(:stale_notification_config)

      outputs = health(true)
      scopes = outputs ++ losses(outputs, true)

      %{
        revision: Mondek.NotificationPolicy.active_revision!(),
        scopes: if(length(scopes) > @limit, do: :overflow, else: scopes)
      }
    end)
  end

  # Under exclusive activation only read the bounded published selectors.
  # Constant false joins eliminate all live owner, case and impact reads.
  def boundary(live \\ false) do
    outputs = health(live)
    scopes = outputs ++ losses(outputs, live)
    if length(scopes) > @limit, do: raise(ArgumentError, "Preview supports at most 5000 scopes")

    %{
      scopes: Enum.sort_by(scopes, & &1.id),
      revision: Mondek.NotificationPolicy.active_revision!(),
      generation:
        Repo.query!("SELECT generation, file_revision FROM notification_activation").rows
    }
  end

  defp health(live) do
    rows =
      Repo.all(
        from s in ResultStream,
          join: a in Assignment,
          on: a.id == s.assignment_id,
          left_join: d in Configuration,
          on: d.assignment_id == a.id and d.generation == a.desired_generation,
          left_join: c in Configuration,
          on:
            c.assignment_id == a.id and c.generation == a.authorized_generation and
              a.authorized_generation != a.desired_generation,
          left_join: i in Incident,
          on: ^live and i.stream_id == s.id and i.status == "open",
          left_join: m in CorrelationMembership,
          on:
            ^live and is_nil(m.ended_at) and
              (m.incident_id == i.id or m.condition_incident_id == i.condition_incident_id),
          where: is_nil(s.retired_at) and is_nil(a.retired_at),
          limit: ^(@limit + 1),
          select:
            {s.id, a.runner_id, a.source_id, a.source_key, s.result_key, s.environment, s.target,
             s.condition, i.id, i.condition_incident_id, i.health, i.impacts, m.case_id,
             a.interval_seconds, s.admission_generation, a.authorized_generation,
             a.desired_generation,
             Mondek.NotificationUrgency.declarations(c.definition, s.result_key),
             Mondek.NotificationUrgency.declarations(d.definition, s.result_key)}
      )

    for {stream, runner, source, check, output, environment, target, condition, incident, group,
         health, impacts, case_id, interval, admitted, assignment_generation, desired, current,
         proposed} <- rows do
      # A new or rebound output has no authorized configuration of its own yet.
      authorized =
        if assignment_generation && assignment_generation >= admitted, do: assignment_generation

      selector = health_selector(runner, source, check, output, environment, target, condition)

      %{
        id: "output:" <> stream,
        interval_seconds: interval,
        selector: selector,
        assignment_generation: assignment_generation,
        source_urgency: %{
          authorized_generation: authorized,
          desired_generation: desired,
          pending: authorized != desired,
          current: if(is_nil(authorized) or authorized == desired, do: proposed, else: current),
          desired: proposed
        },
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

  @doc false
  def health_selector(runner, source, check, output, environment, target, condition) do
    %{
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
  end

  defp losses(outputs, live) do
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
          where: ^live and i.status == "open",
          select: {i.scope_key, i.id},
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
        open: if(open[id], do: %{monitoring_incident_id: open[id]})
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
