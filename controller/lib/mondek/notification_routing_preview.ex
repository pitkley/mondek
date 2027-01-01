# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationRoutingPreview do
  @moduledoc """
  Evaluate inventory without planning a delivery. Operator diagnostics stay
  outside the recipient projections. Never copy a stream, payload, incident
  title or shared condition summary into an action.
  """
  import Mondek.NotificationRoute, only: [matches?: 2]
  alias Mondek.{NotificationChoices, NotificationProject, NotificationRoute}
  alias Mondek.NotificationUrgency, as: Urgency

  @dynamic ~w(impact_key severity urgency)
  @page_size 10

  def page(scopes, number), do: Enum.slice(scopes, (number - 1) * @page_size, @page_size)

  def evaluate(project, scopes, available, page, approving \\ false) do
    initial = %{
      rows: [],
      approvals: MapSet.new(),
      evaluations: 0,
      seen: MapSet.new(),
      blocked: 0,
      missed_immediate: 0,
      excluded: 0
    }

    offset = (page - 1) * @page_size

    state =
      scopes
      |> groups(project, offset, approving)
      |> Enum.reduce(initial, fn [{scope, index} | _] = group, state ->
        size = length(group)
        {row, marks} = review_scope(project, scope, available)

        evaluations = state.evaluations + size * (length(row.actions) + choice_cost(row))

        if evaluations > 100_000,
          do: raise(ArgumentError, "Preview exceeds 100000 action scenarios")

        rows =
          if index >= offset and index < offset + @page_size,
            do: [row | state.rows],
            else: state.rows

        approvals =
          if approving do
            Mondek.NotificationPublication.collect(project, scope, row, state.approvals)
          else
            state.approvals
          end

        %{
          state
          | approvals: approvals,
            rows: rows,
            evaluations: evaluations,
            seen: MapSet.union(state.seen, marks),
            blocked: state.blocked + size * count(row.status == "blocked"),
            excluded: state.excluded + size * count(row.status == "intentionally_blocked"),
            missed_immediate: state.missed_immediate + size * row.missed_immediate
        }
      end)

    conflicts = possible_ties(project.routes)

    unknown_blocks =
      if MapSet.size(project.blocks) == 0 do
        []
      else
        ids = MapSet.new(scopes, &NotificationProject.block_selector/1)
        MapSet.difference(project.blocks, ids) |> Enum.sort()
      end

    report = %{
      page: page,
      page_size: @page_size,
      total: length(scopes),
      rows: Enum.reverse(state.rows),
      blocked: state.blocked,
      missed_immediate: state.missed_immediate,
      excluded: state.excluded,
      unknown_blocks: unknown_blocks,
      conflicts: Enum.take(conflicts, 100),
      conflict_count: length(conflicts),
      rules: diagnostics(project, state.seen)
    }

    if approving, do: {report, state.approvals}, else: report
  end

  @doc false
  def issues(project, scopes, available) do
    for [{first, _} | _] = group <- groups(scopes, project, nil, false),
        {row, _} = review_scope(project, first, available),
        {reason, urgent} <- failures(row) ++ choice_failures(row),
        {scope, _} <- group,
        into: %{} do
      key =
        :crypto.hash(
          :sha256,
          :erlang.term_to_binary({NotificationProject.block_selector(scope), reason}, [
            :deterministic
          ])
        )

      {Base.encode16(key, case: :lower), urgent}
    end
  end

  # Only off-page aggregate counts and diagnostics can share an evaluation.
  # Without overrides or blocks, the rules inspect only their match keys,
  # current urgency, impacts and denials. Always keep full rows and approvals
  # individual, and derive each issue identity from its own scope.
  defp groups(scopes, project, offset, approving) do
    indexed = Enum.with_index(scopes)

    if approving or Map.has_key?(project, :choice_groups) or project.overrides != [] or
         MapSet.size(project.blocks) > 0 do
      Enum.map(indexed, &[&1])
    else
      keys =
        Enum.flat_map(project.mappings ++ project.routes, &Map.keys(&1["match"])) |> Enum.uniq()

      Enum.chunk_by(indexed, fn
        {%{selector: %{"kind" => "health"} = fact} = scope, index}
        when is_nil(offset) or index < offset or index >= offset + @page_size ->
          {Map.take(fact, keys), scope[:source_urgency][:current], scope.impacts, scope[:denied]}

        {_, index} ->
          index
      end)
    end
  end

  # Alternative-only destinations have no ordinary action to report drift.
  # Losing one disables the menu, but never counts as a missed baseline page.
  defp choice_failures(row) do
    for group <- Map.get(row, :choice_groups, []),
        group.reason == "unavailable_destination",
        do: {{:choice, group.id, group.severity, group.impact_key}, false}
  end

  defp failures(%{reason: reason} = row) when reason in ~w(unmapped restricted),
    do: [{reason, row.missed_immediate > 0}]

  defp failures(row) do
    for action <- row.actions, action.status == "blocked", not action.hypothetical_impact do
      {{action.recipient, action.reason, action.rule_id, action.severity, action.impact_key,
        action.preference.urgency}, action.preference.urgency == "immediate"}
    end
  end

  defp count(true), do: 1
  defp count(false), do: 0

  defp choice_cost(%{choice_groups: groups}) do
    Enum.sum(
      for g <- groups,
          do:
            length(g.fallback) +
              Enum.sum(for a <- g.alternatives, do: length(a.sends) + length(a.omissions))
    )
  end

  defp choice_cost(_), do: 0

  defp with_choices(row, %{choice_groups: _} = project, scope, available) do
    supporters = [%{"selector" => scope.selector, "denied" => Map.get(scope, :denied, [])}]

    groups =
      row.actions
      |> Enum.group_by(&{&1.severity, &1.impact_key})
      |> Enum.sort()
      |> Enum.flat_map(fn {_, actions} ->
        NotificationChoices.menus(project, project, actions, supporters, available)
      end)
      |> Enum.map(&Mondek.NotificationProviderPreview.annotate(project, scope, &1))

    selectable = Enum.flat_map(groups, & &1.selectable)

    ready = MapSet.new(for g <- groups, g.status == "ready", do: g.id)

    grants =
      for group <- project.choice_groups,
          group["id"] in ready,
          grant <- group["selectable"],
          do: grant["id"]

    row
    |> Map.put(:choice_groups, groups)
    |> Map.update!(:excluded_recipients, &(&1 -- Enum.uniq(selectable)))
    |> Map.update!(:mapping_ids, &(&1 ++ grants))
  end

  defp with_choices(row, _, _, _), do: row

  defp review_scope(project, scope, available) do
    fact = scope.selector
    granted = Enum.filter(project.mappings, &matches?(fact, &1["match"]))
    mappings = Enum.reject(granted, &(&1["recipient"] in Map.get(scope, :denied, [])))
    routes = Enum.filter(project.routes, &matches?(fact, Map.drop(&1["match"], @dynamic)))
    recipients = mappings |> Enum.map(& &1["recipient"]) |> Enum.uniq() |> Enum.sort()
    block = NotificationProject.block_selector(scope)
    excluded = MapSet.member?(project.blocks, block)
    restricted = not excluded and granted != [] and mappings == []
    source = scope[:source_urgency]
    {choices, marks, warnings} = preferences(project, fact, recipients, scope.impacts, source)
    marks = Enum.reduce(mappings, marks, &MapSet.put(&2, {&1["id"], :winner}))

    marks =
      for grant <- NotificationChoices.grants(project) ++ granted,
          matches?(fact, grant["match"]),
          reduce: marks do
        seen -> MapSet.put(seen, {grant["id"], :inventory})
      end

    marks =
      Enum.reduce(routes, marks, fn rule, seen ->
        id = rule["id"]
        seen = MapSet.put(seen, {id, :inventory})

        if rule["recipient"] in recipients do
          seen = MapSet.put(seen, {id, :authorized})

          if rule["match"]["impact_key"] in scope.impacts,
            do: MapSet.put(seen, {id, :observed}),
            else: seen
        else
          seen
        end
      end)

    {actions, marks} =
      if excluded do
        {[], marks}
      else
        for recipient <- recipients, reduce: {[], marks} do
          acc ->
            rules = Enum.filter(routes, &(&1["recipient"] == recipient))
            scenario_rules = if Map.has_key?(project, :choice_groups), do: routes, else: rules
            scenarios = scenarios(fact, choices, recipient, scenario_rules, scope.impacts)

            Enum.reduce(scenarios, acc, fn scenario, {actions, seen} ->
              {action, seen} =
                select_action(project.recipients[recipient], scenario, rules, available, seen)

              projection = if action.status == "direct", do: scope.id
              {[Map.put(action, :evidence_scope, projection) | actions], seen}
            end)
        end
      end

    failures = Enum.filter(actions, &(&1.status == "blocked"))

    missed =
      if recipients == [] and !excluded do
        unassigned_immediate(project, fact, choices, scope.impacts)
      else
        Enum.count(
          failures,
          &(&1.preference.urgency == "immediate" and not &1.hypothetical_impact)
        )
      end

    status =
      cond do
        excluded -> "intentionally_blocked"
        recipients == [] or failures != [] -> "blocked"
        true -> "reviewed"
      end

    row = %{
      scope: scope.id,
      block_selector: block,
      selector: fact,
      warnings: pending_warnings(source) ++ warnings,
      status: status,
      open: scope.open,
      mapping_ids: Enum.map(mappings, & &1["id"]),
      missed_immediate: missed,
      reason:
        cond do
          restricted -> "restricted"
          recipients == [] and !excluded -> "unmapped"
          true -> nil
        end,
      actions: Enum.reverse(actions),
      excluded_recipients:
        Map.keys(project.recipients)
        |> Enum.reject(&(&1 in recipients and !excluded))
        |> Enum.sort()
    }

    row = if source, do: Map.put(row, :source_urgency, source), else: row
    row = with_choices(row, project, scope, available)
    marks = Enum.reduce(row.mapping_ids, marks, &MapSet.put(&2, {&1, :winner}))
    {Map.merge(row, Map.take(scope, [:context_validity])), marks}
  end

  defp pending_warnings(%{authorized_generation: nil}),
    do: ["Awaiting first authorization. Preview uses the desired generation."]

  defp pending_warnings(%{pending: true}),
    do: ["Desired generation pending. Preview uses the authorized generation."]

  defp pending_warnings(_), do: []

  defp unassigned_immediate(_, %{"kind" => "health"}, choices, observed) do
    Enum.count(~w(warn crit), fn field ->
      Enum.any?([nil | observed], fn key -> choices[key][field].urgency == "immediate" end)
    end)
  end

  defp unassigned_immediate(project, fact, _, _),
    do: count(Urgency.loss(project.urgency, fact, nil).urgency == "immediate")

  defp preferences(project, %{"kind" => "health"} = fact, _, observed, source) do
    matching =
      Enum.filter(
        project.overrides,
        &matches?(fact, Map.take(&1, ~w(source_id check_key output_key)))
      )

    seen =
      Enum.reduce(matching, MapSet.new(), fn rule, seen ->
        seen = MapSet.put(seen, {rule["id"], :inventory})

        if rule["impact_key"] in observed,
          do: MapSet.put(seen, {rule["id"], :observed}),
          else: seen
      end)

    check = source[:current]["check"] || %{}
    output = source[:current]["output"] || %{}

    choices =
      Map.new([nil | observed ++ Enum.map(matching, & &1["impact_key"])] |> Enum.uniq(), fn
        nil ->
          {nil, Urgency.health(project.urgency, fact, check, output)}

        impact ->
          {impact,
           Urgency.health(project.urgency, Map.put(fact, "impact_key", impact), check, output)}
      end)

    fields = Map.values(choices)
    marks = fields |> Enum.flat_map(&Map.values/1) |> Enum.reduce(seen, &winner/2)
    {choices, marks, fields |> Enum.flat_map(&Urgency.warnings/1) |> Enum.uniq()}
  end

  defp preferences(project, fact, recipients, _, _) do
    seen =
      for rule <- project.losses,
          matches?(fact, Map.take(rule, ~w(runner_id coverage_source_id))),
          reduce: MapSet.new() do
        seen ->
          seen = MapSet.put(seen, {rule["id"], :inventory})

          if recipients != [] and (is_nil(rule["recipient"]) or rule["recipient"] in recipients),
            do: MapSet.put(seen, {rule["id"], :authorized}),
            else: seen
      end

    choices = Map.new(recipients, &{&1, Urgency.loss(project.urgency, fact, &1)})
    {choices, Enum.reduce(Map.values(choices), seen, &winner/2), []}
  end

  defp winner(%{rule_id: id}, seen), do: MapSet.put(seen, {id, :winner})
  defp winner(_, seen), do: seen

  defp scenarios(%{"kind" => "health"} = fact, choices, _, rules, observed) do
    keys = for rule <- rules, key = rule["match"]["impact_key"], key, do: key

    for severity <- ~w(WARN CRIT),
        impact <- [nil | Enum.sort(Enum.uniq(keys ++ Map.keys(choices)) -- [nil])] do
      choice = Map.get(choices, impact, choices[nil])[String.downcase(severity)]

      selector =
        Map.merge(fact, %{
          "severity" => severity,
          "urgency" => choice.urgency,
          "impact_key" => impact
        })

      {selector, choice, impact != nil and impact not in observed}
    end
  end

  defp scenarios(fact, choices, recipient, _, _) do
    choice = choices[recipient]
    [{Map.put(fact, "urgency", choice.urgency), choice, false}]
  end

  defp select_action(owner, {selector, choice, future}, rules, available, seen) do
    {action, candidates} = NotificationRoute.select(owner, [{selector, choice}], rules, available)
    seen = Enum.reduce(candidates, seen, &MapSet.put(&2, {&1, :candidate}))

    marks =
      case action do
        %{conflicts: ids} -> Enum.reduce(ids, seen, &MapSet.put(&2, {&1, :tie}))
        %{rule_id: nil} -> seen
        %{rule_id: id} -> MapSet.put(seen, {id, :winner})
      end

    report =
      action
      |> Map.delete(:intended_destinations)
      |> Map.merge(%{
        hypothetical_impact: future,
        held_destinations: [],
        recovery_if_attempted: action.destinations
      })

    {report, marks}
  end

  # Even a currently absent output can appear later. Exact selectors overlap
  # when their common fields agree. Only a higher rule that covers the
  # intersection can remove the tie. Enumerate both finite dimensions.
  defp possible_ties(routes) do
    pairs =
      for a <- routes,
          b <- routes,
          a["id"] < b["id"],
          a["recipient"] == b["recipient"],
          a["priority"] == b["priority"],
          compatible?(a["match"], b["match"]),
          overlap_wins?(Map.merge(a["match"], b["match"]), a, routes),
          into: MapSet.new(),
          do: [a["id"], b["id"]]

    Enum.sort(pairs)
  end

  defp compatible?(a, b),
    do: Enum.all?(a, fn {key, value} -> !Map.has_key?(b, key) or b[key] == value end)

  defp overlap_wins?(overlap, rule, routes) do
    higher =
      Enum.filter(
        routes,
        &(&1["recipient"] == rule["recipient"] and &1["priority"] > rule["priority"])
      )

    severities = if overlap["kind"] == "health", do: ~w(WARN CRIT), else: [nil]

    Enum.any?(severities, fn severity ->
      Enum.any?(~w(routine immediate), fn urgency ->
        selector = %{"severity" => severity, "urgency" => urgency}

        compatible?(overlap, selector) and
          not Enum.any?(higher, &matches?(Map.merge(overlap, selector), &1["match"]))
      end)
    end)
  end

  defp diagnostics(project, seen) do
    groups = [
      {"mapping", project.mappings ++ NotificationChoices.grants(project)},
      {"route", project.routes},
      {"override", project.overrides},
      {"loss_override", project.losses}
    ]

    for {type, rules} <- groups, rule <- rules do
      id = rule["id"]
      selector = rule["match"] || Map.drop(rule, ~w(id priority warn crit loss recipient))

      status =
        cond do
          {id, :tie} in seen ->
            "tie"

          type == "mapping" and {id, :winner} in seen ->
            "matched"

          {id, :inventory} not in seen ->
            "no_inventory"

          type == "mapping" ->
            "no_authorized_match"

          type in ["route", "loss_override"] and {id, :authorized} not in seen ->
            "no_authorized_match"

          selector["impact_key"] && {id, :observed} not in seen ->
            "pending_impact"

          {id, :winner} in seen ->
            "matched"

          type == "route" and {id, :candidate} not in seen ->
            "inactive"

          true ->
            "lower_priority"
        end

      %{type: type, id: id, selector: selector, recipient: rule["recipient"], status: status}
    end
  end
end
