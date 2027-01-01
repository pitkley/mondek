# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationChoiceGroup do
  @moduledoc """
  Validates complete offline choices against the ordinary recipient graph.
  Each destination has exactly one owner across the entire project. Therefore
  a destination is an unambiguous action key once ownership has been checked.
  """
  alias Mondek.{NotificationRoute, NotificationUrgency}

  def compile!(project, groups) do
    routes = Map.new(project.routes, &{&1["id"], &1})
    grants = Enum.flat_map(groups, & &1["selectable"])
    distinct!(Enum.flat_map(groups, &array!(&1["routes"], 1..16)), "choice route")

    for group <- groups do
      NotificationUrgency.id!(group["id"])
      winners = Enum.map(group["routes"], &(routes[&1] || fail!("Unknown choice route")))
      validate_scope!(winners, group["selectable"], project)
      validate_alternatives!(group, winners, project)
    end

    validate_grants!(groups, routes, project.mappings)

    # A recipient granted only selectable scope never gets an implicit fallback.
    selectable = MapSet.new(grants, & &1["recipient"])
    ordinary = MapSet.new(project.mappings, & &1["recipient"])
    isolated = MapSet.difference(selectable, ordinary)
    fallbacks = for {id, owner} <- project.recipients, id not in isolated, do: owner["fallback"]

    sends =
      for g <- groups,
          option <- g["alternatives"],
          send <- option["sends"],
          do: send["destination"]

    direct = Enum.flat_map(project.routes, & &1["destinations"])

    selected =
      fallbacks ++ direct ++ sends ++ [project.operator["destination"]]

    Map.merge(project, %{choice_groups: groups, selected: Enum.sort(Enum.uniq(selected))})
  end

  # A shared impact may have WARN and CRIT supporters at the same highest
  # urgency. Different owners can each win a route on a different supporter.
  # One owner, however, has at most one winning route per fact.
  defp validate_grants!(groups, routes, ordinary) do
    selectable = for group <- groups, grant <- group["selectable"], do: {group, grant}

    for {group, grant} <- selectable do
      if grant["match"]["kind"] != "health", do: fail!("Selectable grants require health scope")

      if Enum.any?(ordinary, &overlaps?(grant, &1)),
        do: fail!("Selectable grant overlaps ordinary mapping")

      for {other, next} <- selectable,
          group["id"] < other["id"],
          overlaps?(grant, next),
          a <- group["routes"],
          b <- other["routes"],
          can_win_together?(routes[a], routes[b]),
          do: fail!("Overlapping selectable grants")
    end
  end

  defp can_win_together?(a, b) do
    a["match"]["urgency"] == b["match"]["urgency"] and
      (a["recipient"] != b["recipient"] or
         compatible?(Map.take(a["match"], ["severity"]), b["match"]))
  end

  defp overlaps?(a, b),
    do: a["recipient"] == b["recipient"] and compatible?(a["match"], b["match"])

  defp validate_scope!(winners, grants, project) do
    distinct!(Enum.map(winners ++ grants, & &1["recipient"]), "choice participant")

    for route <- winners do
      match = route["match"]

      unless match["kind"] == "health" and match["urgency"] in ~w(routine immediate),
        do: fail!("Choice routes require explicit health urgency")

      if match["urgency"] == "immediate",
        do: interrupting!(project, route["recipient"], route["destinations"])
    end

    scope =
      Enum.reduce(winners ++ grants, %{}, fn row, shared ->
        unless compatible?(shared, row["match"]), do: fail!("Incompatible choice selectors")
        Map.merge(shared, row["match"])
      end)

    # Publisher grants form a prefix hierarchy (runner/source, check, output).
    # If a common fact can exist, its narrowest mapping witnesses all grants.
    owners = MapSet.new(winners, & &1["recipient"])

    candidates =
      Enum.filter(
        project.mappings,
        &(MapSet.member?(owners, &1["recipient"]) and compatible?(scope, &1["match"]))
      )

    unless Enum.any?(candidates, fn anchor ->
             selector = Map.merge(scope, anchor["match"])

             authorized =
               for mapping <- candidates,
                   NotificationRoute.matches?(selector, mapping["match"]),
                   into: MapSet.new(),
                   do: mapping["recipient"]

             MapSet.equal?(owners, authorized)
           end),
           do: fail!("No jointly authorized baseline")
  end

  defp validate_alternatives!(group, winners, project) do
    participants = MapSet.new(winners ++ group["selectable"], & &1["recipient"])

    baseline =
      for rule <- winners,
          id <- rule["destinations"],
          into: %{},
          do: {id, rule["match"]["urgency"]}

    alternatives = array!(group["alternatives"], 0..15)

    effects =
      for option <- alternatives do
        fields!(option, ~w(id sends omissions))

        if NotificationUrgency.id!(option["id"]) == "fallback",
          do: fail!("Reserved fallback option ID")

        sends = array!(option["sends"], 0..16)
        omissions = array!(option["omissions"], 0..16)

        for row <- sends ++ omissions do
          unless is_map(row) and MapSet.member?(participants, row["recipient"]) and
                   project.endpoints[row["destination"]] == row["recipient"],
                 do: fail!("Unknown or unauthorized choice destination")
        end

        distinct!(Enum.map(sends ++ omissions, & &1["destination"]), "choice action")
        sent = sends!(sends, baseline, project)
        omitted = Map.drop(baseline, Map.keys(sent))

        unless Enum.sort(Map.keys(omitted)) == Enum.sort(Enum.map(omissions, & &1["destination"])),
          do: fail!("Account for each omitted baseline action exactly once")

        replacement? = map_size(Map.drop(sent, Map.keys(baseline))) > 0
        for omission <- omissions, do: omission!(omission, replacement?)

        {sent, Enum.sort(omissions)}
      end

    # A provider may choose between many alternatives, but it can control
    # only one ordinary destination across the entire menu.
    omittable =
      for option <- alternatives, row <- option["omissions"], uniq: true, do: row["destination"]

    if length(omittable) > 1,
      do: fail!("Only one baseline destination may be omitted per choice group")

    selected =
      for option <- alternatives,
          send <- option["sends"],
          into: MapSet.new(),
          do: send["recipient"]

    unless Enum.all?(group["selectable"], &(&1["recipient"] in selected)),
      do: fail!("Unused selectable grant")

    distinct!(Enum.map(alternatives, & &1["id"]), "alternative ID")
    distinct!([{baseline, []} | effects], "choice outcome")
  end

  defp sends!(sends, baseline, project) do
    for {id, rows} <- Enum.group_by(sends, & &1["recipient"]) do
      urgent =
        for row <- rows,
            row["urgency"] == "immediate",
            not Map.has_key?(baseline, row["destination"]),
            do: row["destination"]

      if urgent != [], do: interrupting!(project, id, urgent)
    end

    Map.new(sends, fn row ->
      fields!(row, ~w(recipient destination urgency))
      id = row["destination"]

      unless row["urgency"] in ~w(routine immediate) and
               Map.get(baseline, id, row["urgency"]) == row["urgency"],
             do: fail!("Invalid urgency or reclassification of a baseline action")

      {id, row["urgency"]}
    end)
  end

  defp omission!(%{"disposition" => "defer"} = row, _) do
    fields!(row, ~w(recipient destination disposition seconds))
    unless row["seconds"] in 1..86_400, do: fail!("Defer requires 1–86400 seconds")
  end

  defp omission!(row, replacement?) do
    fields!(row, ~w(recipient destination disposition))

    unless row["disposition"] == "until_change" or
             (row["disposition"] == "replaced" and replacement?),
           do: fail!("Expected explicit silence or a replacement send")
  end

  defp interrupting!(project, id, destinations) do
    unless Enum.any?(destinations, &(&1 in project.recipients[id]["interrupting"])),
      do: fail!("Immediate requires an interrupting destination")
  end

  defp compatible?(a, b), do: Enum.all?(a, fn {k, v} -> Map.get(b, k, v) == v end)

  defp distinct!(values, label) do
    if values != Enum.uniq(values), do: fail!("Duplicate #{label}")
  end

  defp fields!(row, fields) do
    unless is_map(row) and Enum.sort(Map.keys(row)) == Enum.sort(fields),
      do: fail!("Expected exactly #{Enum.join(fields, ", ")}")
  end

  defp array!(values, range) when is_list(values) do
    if length(values) not in range, do: fail!("Invalid choice array size")
    values
  end

  defp array!(_, _), do: fail!("Expected choice array")
  defp fail!(message), do: raise(ArgumentError, message)
end
