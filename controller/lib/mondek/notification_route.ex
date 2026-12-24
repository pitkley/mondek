# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationRoute do
  @moduledoc """
  A single route for one recipient and fact. Input choices are real
  selector/preference pairs tied for highest urgency. A route must match
  one complete pair. Never construct a selector from independent maxima.
  """

  def matches?(fact, match), do: Enum.all?(match, fn {k, v} -> fact[k] == v end)

  def select(owner, choices, rules, available) do
    candidates =
      for rule <- rules,
          rule["recipient"] == owner["id"],
          pair =
            Enum.find(choices, fn {selector, choice} ->
              choice.urgency != "unspecified" and matches?(selector, rule["match"])
            end),
          do: {rule, pair}

    priority =
      candidates |> Enum.map(fn {rule, _} -> rule["priority"] end) |> Enum.max(fn -> nil end)

    winners = Enum.filter(candidates, fn {rule, _} -> rule["priority"] == priority end)
    action = resolve(owner, hd(choices), winners, available)

    action =
      case winners do
        [{%{"batch" => b}, {selector, _}}] ->
          Map.put(
            action,
            :batch,
            Map.merge(b, Map.take(selector, ~w(environment target_kind target_key)))
          )

        _ ->
          action
      end

    {action, for({rule, _} <- candidates, do: rule["id"])}
  end

  defp resolve(owner, pair, [], available),
    do: dispatch(owner, pair, [owner["fallback"]], nil, available)

  defp resolve(owner, _, [{rule, pair}], available),
    do: dispatch(owner, pair, rule["destinations"], rule, available)

  defp resolve(owner, pair, tied, _) do
    conflicts = Enum.sort(for {rule, _} <- tied, do: rule["id"])

    Map.merge(base(owner, pair), %{
      status: "blocked",
      reason: "route_tie",
      conflicts: conflicts,
      destinations: [],
      intended_destinations: [],
      rule_id: nil,
      protected: false,
      exact_case_eligible: false
    })
  end

  defp base(owner, {selector, choice}) do
    %{
      recipient: owner["id"],
      preference: choice,
      severity: selector["severity"],
      impact_key: selector["impact_key"]
    }
  end

  defp dispatch(owner, pair, ids, rule, available) do
    base = base(owner, pair)
    protected = rule != nil and rule["protected"] == true
    immediate = base.preference.urgency == "immediate"

    reason =
      cond do
        immediate and is_nil(rule) -> "missing_immediate_route"
        immediate and not Enum.any?(ids, &(&1 in owner["interrupting"])) -> "not_interrupting"
        not Enum.all?(ids, &MapSet.member?(available, &1)) -> "unavailable_destination"
        true -> nil
      end

    Map.merge(base, %{
      status: if(reason, do: "blocked", else: "direct"),
      reason: reason,
      destinations: if(reason, do: [], else: ids),
      intended_destinations: if(reason == "missing_immediate_route", do: [], else: ids),
      rule_id: rule && rule["id"],
      protected: protected,
      exact_case_eligible:
        is_nil(reason) and not protected and not immediate and not is_nil(base.severity)
    })
  end
end
