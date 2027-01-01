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
  # Keep the fixed overflow probe visible to PostgreSQL even in generic plans.
  @health_limit @limit + 1
  @work_page 10

  def read(page, context_page \\ nil, project \\ nil, install \\ false) do
    Mondek.Investigation.read(fn ->
      at = Monitoring.now()

      unless Mondek.NotificationActivation.current?(),
        do: Repo.rollback(:stale_notification_config)

      boundary(true, project, if(install, do: :prepare, else: :full))
      |> Map.put(:work, work(page, at))
      |> include_context(context_page)
      |> include_restrictions(project)
    end)
  end

  @doc false
  def delegation_boundary(project),
    do: boundary(false, project) |> include_restrictions(project)

  @doc false
  def install_boundary(project),
    do: boundary(false, project, :verify) |> include_restrictions(project)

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
    boundary(live, nil)
  end

  defp boundary(live, project, mode \\ :full) do
    schemas = match?(%{choice_groups: _}, project)
    outputs = health(live, schemas, mode)
    lost = losses(outputs, live)
    scopes = outputs ++ if(schemas, do: Enum.map(lost, &Map.put(&1, :schemas, nil)), else: lost)
    if length(scopes) > @limit, do: raise(ArgumentError, "Preview supports at most 5000 scopes")

    scopes = Enum.sort_by(scopes, & &1.id)

    inventory = %{
      scopes: scopes,
      revision: Mondek.NotificationPolicy.active_revision!(),
      generation:
        Repo.query!("SELECT generation, file_revision FROM notification_activation").rows
    }

    if mode == :full do
      inventory
    else
      {versions, clean} = Enum.unzip(Enum.map(scopes, &Map.pop(&1, :configuration_version)))

      Map.put(%{inventory | scopes: clean}, :versions, versions)
    end
  end

  # Only choice reviews need context. Keep the two admission markers independent
  # while sharing the generation join and the decompressed configuration.
  defmacrop review_fields(definition, key, admitted) do
    quote do
      fragment(
        "(SELECT (? || ARRAY[CASE WHEN ? THEN ? END]) FROM (SELECT ? #> '{}' AS doc OFFSET 0) AS cfg)",
        Mondek.NotificationUrgency.declaration_fields(fragment("cfg.doc"), unquote(key)),
        unquote(admitted),
        Mondek.ContextEvidence.context_schema(fragment("cfg.doc"), unquote(key)),
        unquote(definition)
      )
    end
  end

  defp health_query(live) do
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
      limit: @health_limit,
      select: %{
        row:
          {s.id, a.runner_id, a.source_id, a.source_key, s.result_key, s.environment, s.target,
           s.condition, i.id, i.condition_incident_id, i.health, i.impacts, m.case_id,
           a.interval_seconds, s.admission_generation, a.authorized_generation,
           a.desired_generation}
      }
  end

  defp health(live, schemas \\ false, mode \\ :full) do
    query = health_query(live)
    # Physical row versions are strictly local to one prepare/verify pair.
    # Include both joins and the inputs that decide admission even when a
    # generation has no configuration row. Never put these in review tokens.
    query =
      if mode == :full do
        query
      else
        select_merge(query, [s, a, d, c], %{
          version: {
            a.id,
            s.admission_generation,
            a.authorized_generation,
            a.desired_generation,
            d.id,
            fragment("?.xmin::text", d),
            fragment("?.ctid::text", d),
            c.id,
            fragment("?.xmin::text", c),
            fragment("?.ctid::text", c)
          }
        })
      end

    query =
      cond do
        mode == :verify ->
          query

        schemas ->
          select_merge(query, [s, a, d, c], %{
            current:
              review_fields(
                c.definition,
                s.result_key,
                a.authorized_generation >= s.admission_generation
              ),
            proposed: review_fields(d.definition, s.result_key, true)
          })

        true ->
          select_merge(query, [s, _a, d, c], %{
            current: Mondek.NotificationUrgency.declaration_pair(c.definition, s.result_key),
            proposed: Mondek.NotificationUrgency.declaration_pair(d.definition, s.result_key)
          })
      end

    Enum.map(Repo.all(query), fn %{row: row} = result ->
      {stream, runner, source, check, output, environment, target, condition, incident, group,
       health, impacts, case_id, interval, admitted, assignment_generation, desired} = row

      # A new or rebound output has no authorized configuration of its own yet.
      authorized =
        if assignment_generation && assignment_generation >= admitted, do: assignment_generation

      {proposed, desired_schema} = split_fields(result[:proposed], schemas and mode != :verify)
      {current, current_schema} = split_fields(result[:current], schemas and mode != :verify)
      selector = health_selector(runner, source, check, output, environment, target, condition)

      scope = %{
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

      scope =
        if mode == :full, do: scope, else: Map.put(scope, :configuration_version, result.version)

      if schemas do
        current_schema = if authorized == desired, do: desired_schema, else: current_schema
        Map.put(scope, :schemas, {current_schema, desired_schema})
      else
        scope
      end
    end)
  end

  # Choice reviews append one nullable schema to the optional urgency pair.
  # A NULL pair concatenated with ARRAY[schema] leaves just the schema.
  defp split_fields(fields, false), do: {Mondek.NotificationUrgency.declarations(fields), nil}
  defp split_fields([schema], true), do: {%{}, schema}

  defp split_fields([check, output, schema], true),
    do: {Mondek.NotificationUrgency.declarations([check, output]), schema}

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
