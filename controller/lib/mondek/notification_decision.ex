# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationDecision do
  @moduledoc """
  Pure comparison of frozen native facts under a pinned notification project.
  Live controls restrict supporters. Current policy can restrict recipients
  and destinations, but cannot supply new routes, grants or preferences.
  """

  alias Mondek.{NotificationProject, NotificationRoute, NotificationUrgency}

  @rank %{"unspecified" => 0, "routine" => 1, "immediate" => 2}

  @doc """
  Return one comparison per fact and authorized recipient. The caller supplies
  destination IDs with unchanged private identities, frozen selector data,
  live eligibility and any denied recipients for each supporter.
  """
  def evaluate(nil, _, _, _), do: []
  def evaluate(_, nil, _, _), do: []

  def evaluate(pinned, current, facts, available) do
    for fact <- Enum.sort_by(facts, & &1["id"]),
        {recipient, supporters} <- authorized(fact, pinned, current) do
      eligible =
        supporters
        |> Enum.filter(&(&1["eligible"] == true))
        |> Enum.sort_by(&{&1["id"], &1["severity"], &1["impact_key"]})

      choices =
        for supporter <- eligible,
            pair = preference(pinned.urgency, recipient, fact, supporter),
            do: {supporter["id"], pair}

      action =
        case choices do
          [] -> held(recipient)
          _ -> route(pinned, current, recipient, choices, available)
        end

      Map.merge(action, %{
        fact_id: fact["id"],
        # The worker consumes this private index to filter gate diagnostics.
        # Held supporters can explain a hold but cannot contribute evidence.
        gate_supporter_ids: supporters |> Enum.map(& &1["id"]) |> Enum.uniq() |> Enum.sort(),
        supporter_ids: Enum.map(choices, &elem(&1, 0)) |> Enum.uniq()
      })
    end
  end

  @doc "Compare complete offline menus alongside ordinary actions, one frozen fact at a time."
  def compare(pinned, current, facts, available) do
    for fact <- Enum.sort_by(facts, & &1["id"]) do
      actions = evaluate(pinned, current, [fact], available)

      groups =
        Mondek.NotificationChoices.menus(pinned, current, actions, fact["supporters"], available)

      %{fact_id: fact["id"], actions: actions, choice_groups: groups}
    end
  end

  defp authorized(fact, pinned, current) do
    fact["supporters"]
    |> Enum.flat_map(fn supporter ->
      selector = supporter["selector"]
      original = recipients(pinned, selector)
      allowed = MapSet.intersection(original, recipients(current, selector))

      for id <- allowed, id not in Map.get(supporter, "denied", []), do: {id, supporter}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(&elem(&1, 0))
  end

  @doc false
  def recipients(project, selector) do
    if MapSet.member?(project.blocks, block_selector(selector)) do
      MapSet.new()
    else
      for mapping <- project.mappings,
          NotificationRoute.matches?(selector, mapping["match"]),
          into: MapSet.new(),
          do: mapping["recipient"]
    end
  end

  defp block_selector(%{"kind" => "runner", "runner_id" => id}), do: "runner:" <> id
  defp block_selector(%{"kind" => "coverage", "coverage_source_id" => id}), do: "coverage:" <> id
  defp block_selector(selector), do: NotificationProject.block_selector(%{selector: selector})

  @doc "Scheduling hint from frozen supporters, before any live eligibility checks."
  def immediate_health?(project, evidence) do
    recoveries = ~w(closure resolved recovery flapping_recovery)

    evidence["purpose"] not in recoveries and
      get_in(evidence, ["boundary", "kind"]) not in recoveries and
      Enum.any?(evidence["facts"], fn fact ->
        Enum.any?(fact["supporters"], fn supporter ->
          selector = supporter["selector"]
          # Health preferences are shared by all mapped recipients. Eligibility
          # and route selection are still evaluated separately at admission.
          selector["kind"] == "health" and
            match?(
              {_, %{urgency: "immediate"}},
              health_preference(project.urgency, fact, supporter)
            ) and
            MapSet.size(recipients(project, selector)) > 0
        end)
      end)
  end

  defp preference(policy, recipient, fact, supporter) do
    selector = supporter["selector"]

    if selector["kind"] == "health" do
      health_preference(policy, fact, supporter)
    else
      choice = NotificationUrgency.loss(policy, selector, recipient)
      {Map.put(selector, "urgency", choice.urgency), choice}
    end
  end

  defp health_preference(policy, fact, supporter) do
    selector = supporter["selector"]
    severity = supporter["severity"] || fact["severity"]
    impact = supporter["impact_key"] || fact["impact_key"]

    if severity in ~w(WARN CRIT) do
      selector = Map.put(selector, "severity", severity)
      selector = if impact, do: Map.put(selector, "impact_key", impact), else: selector
      field = String.downcase(severity)
      declarations = supporter["declarations"] || %{}
      check = declarations["check"] || %{}
      output = declarations["output"] || %{}
      choice = NotificationUrgency.health(policy, selector, check, output)[field]
      choice = if check[field], do: Map.put(choice, :source_check, check[field]), else: choice
      choice = if output[field], do: Map.put(choice, :source_output, output[field]), else: choice
      {Map.put(selector, "urgency", choice.urgency), choice}
    end
  end

  defp route(pinned, current, recipient, choices, available) do
    # Keep whole co-winning supporter selectors. A lower-urgency supporter
    # cannot redirect a page, even through a higher-priority routing rule.
    groups = Enum.group_by(choices, fn {_, {_, pref}} -> @rank[pref.urgency] end, &elem(&1, 1))
    {_, strongest} = Enum.max_by(groups, &elem(&1, 0))
    owned = MapSet.filter(available, &(current.endpoints[&1] == recipient))

    {action, _} =
      NotificationRoute.select(pinned.recipients[recipient], strongest, pinned.routes, owned)

    Mondek.NotificationBatchPolicy.resolve(action, pinned)
  end

  defp held(recipient) do
    %{
      recipient: recipient,
      preference: nil,
      severity: nil,
      impact_key: nil,
      status: "held",
      reason: "no_eligible_support",
      destinations: [],
      intended_destinations: [],
      rule_id: nil,
      protected: false,
      exact_case_eligible: false
    }
  end
end
