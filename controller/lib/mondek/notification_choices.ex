# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoices do
  @moduledoc """
  Offline menus over ordinary winning health routes. The baseline remains
  executable on its own. A selectable grant never creates a native action.
  """
  alias Mondek.{NotificationDecision, NotificationRoute}

  def grants(project) do
    for group <- Map.get(project, :choice_groups, []), grant <- group["selectable"], do: grant
  end

  def menus(%{choice_groups: groups} = pinned, current, actions, supporters, available) do
    winners = for a <- actions, a.status == "direct", a.rule_id, into: %{}, do: {a.rule_id, a}

    for group <- groups, Enum.all?(group["routes"], &Map.has_key?(winners, &1)) do
      baseline = Enum.map(group["routes"], &Map.fetch!(winners, &1))

      visible =
        if Map.has_key?(hd(baseline), :gate_supporter_ids) do
          ids = MapSet.new(Enum.flat_map(baseline, & &1.gate_supporter_ids))
          Enum.filter(supporters, &(&1["id"] in ids))
        else
          supporters
        end

      menu(group, baseline, visible, pinned, current, available)
    end
  end

  def menus(_, _, _, _, _), do: []

  defp menu(group, baseline, supporters, pinned, current, available) do
    first = hd(baseline)
    selectable = Enum.map(group["selectable"], & &1["recipient"])
    fallback = for a <- baseline, d <- a.destinations, do: original(a, d)
    owners = Enum.map(baseline, & &1.recipient)

    # Only compare a single common fact here. Cross-fact partitioning is a
    # separate step. Never propose a partial menu to compensate for lost access.
    reason =
      cond do
        pinned != current ->
          "policy_changed"

        not Enum.all?(
          baseline,
          &({&1.severity, &1.impact_key} == {first.severity, first.impact_key})
        ) ->
          "different_facts"

        not jointly_allowed?(supporters, owners, pinned, group) ->
          "scope_restricted"

        not available?(group, available) ->
          "unavailable_destination"

        true ->
          nil
      end

    alternatives =
      if reason, do: [], else: Enum.map(group["alternatives"], &alternative(&1, fallback, first))

    %{
      id: group["id"],
      severity: first.severity,
      impact_key: first.impact_key,
      selectable: if(reason, do: [], else: selectable),
      fallback: fallback,
      alternatives: alternatives,
      decision_required: alternatives != [],
      status: if(reason, do: "fallback", else: "ready"),
      reason: reason
    }
  end

  defp jointly_allowed?(supporters, owners, project, group) do
    supporters != [] and
      Enum.all?(supporters, fn s ->
        selector = s["selector"]
        ordinary = NotificationDecision.recipients(project, selector)
        denied = Map.get(s, "denied", [])

        Enum.all?(owners, &(&1 in ordinary and &1 not in denied)) and
          Enum.all?(group["selectable"], fn grant ->
            grant["recipient"] not in ordinary and grant["recipient"] not in denied and
              NotificationRoute.matches?(selector, grant["match"])
          end)
      end)
  end

  defp available?(group, available) do
    Enum.all?(group["alternatives"], fn option ->
      Enum.all?(option["sends"], &MapSet.member?(available, &1["destination"]))
    end)
  end

  @doc false
  def original(a, d) do
    urgency = a.preference.urgency

    describe(
      a.recipient,
      d,
      urgency,
      urgency,
      a.protected,
      a.exact_case_eligible,
      get_in(a, [:batch, "window_seconds"])
    )
  end

  defp alternative(option, fallback, first) do
    sends =
      for send <- option["sends"] do
        Enum.find(
          fallback,
          &(&1.destination == send["destination"] and &1.urgency == send["urgency"])
        ) ||
          describe(
            send["recipient"],
            send["destination"],
            first.preference.urgency,
            send["urgency"],
            Enum.any?(fallback, &(&1.recipient == send["recipient"] and &1.protected)),
            false,
            nil
          )
      end

    %{id: option["id"], sends: sends, omissions: option["omissions"]}
  end

  defp describe(recipient, destination, requested, selected, protected, exact, window) do
    %{
      recipient: recipient,
      destination: destination,
      requested_urgency: requested,
      urgency: selected,
      protected: protected,
      exact_case_eligible: exact,
      batch_window_seconds: window,
      receiver_text:
        "#{String.capitalize(requested)} requested · #{String.capitalize(selected)} selected"
    }
  end
end
