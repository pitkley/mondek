# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationProject do
  @moduledoc """
  Validates a proposed notification project. A mapping grants scope, never a
  destination. Rules can select only destinations owned by that recipient.
  """
  alias Mondek.NotificationUrgency, as: Urgency

  @urgency ~w(version defaults overrides loss_overrides)
  @health ~w(runner_id source_id check_key output_key)
  @selectors ~w(environment condition_namespace condition_key target_kind target_key severity impact_key)
  @levels ~w(unspecified immediate routine)

  @doc "Choice groups are only accepted at the offline preview boundary."
  def compile_preview!(%{"version" => 2} = manifest) do
    project =
      manifest
      |> Map.delete("choice_groups")
      |> Map.put("version", 1)
      |> compile!()

    groups = list!(manifest["choice_groups"], 1..16, "choice groups")

    groups =
      Enum.map(groups, fn group ->
        fields!(group, ~w(id routes selectable alternatives provider))
        if Map.has_key?(group, "provider"), do: Urgency.id!(group["provider"])
        grants = list!(Map.get(group, "selectable", []), 0..15, "selectable")
        Map.put(group, "selectable", Enum.map(grants, &mapping!(&1, project.recipients)))
      end)

    grants = Enum.flat_map(groups, & &1["selectable"])
    list!(project.mappings ++ grants, 0..256, "combined mappings")
    rules = project.mappings ++ project.routes ++ project.overrides ++ project.losses

    distinct!(Enum.map(rules ++ groups ++ grants, & &1["id"]), "rule, mapping or group ID")
    Mondek.NotificationChoiceGroup.compile!(project, groups)
  end

  def compile_preview!(manifest), do: compile!(manifest)

  def compile!(manifest) do
    fields!(
      manifest,
      @urgency ++ ~w(recipients operator mappings routes intentional_blocks batch_hosts)
    )

    for key <- ~w(overrides loss_overrides), do: list!(Map.get(manifest, key, []), 0..256, key)
    urgency = Urgency.compile!(Map.take(manifest, @urgency))
    recipients = list!(manifest["recipients"], 1..16, "recipients")
    owners = Map.new(recipients, &recipient!/1)
    if map_size(owners) != length(recipients), do: fail!("Duplicate recipient ID")

    endpoints = for {id, recipient} <- owners, dest <- recipient["destinations"], do: {dest, id}
    if length(endpoints) > 16, do: fail!("Project exceeds 16 destinations")

    if map_size(Map.new(endpoints)) != length(endpoints),
      do: fail!("Destination has multiple owners")

    operator = manifest["operator"]
    fields!(operator, ~w(recipient destination))
    owner = owner!(owners, operator["recipient"])
    check_owned!(owner, [operator["destination"]])

    mappings = list!(manifest["mappings"], 0..256, "mappings") |> Enum.map(&mapping!(&1, owners))
    routes = list!(manifest["routes"], 0..256, "routes") |> Enum.map(&route!(&1, owners))

    overrides = Map.get(manifest, "overrides", [])

    if Enum.count(routes, & &1["match"]["impact_key"]) + Enum.count(overrides, & &1["impact_key"]) >
         32,
       do: fail!("Preview supports at most 32 impact routes and overrides")

    losses = Map.get(manifest, "loss_overrides", [])
    for rule <- losses, Map.has_key?(rule, "recipient"), do: owner!(owners, rule["recipient"])

    distinct!(
      Enum.map(mappings ++ routes ++ overrides ++ losses, & &1["id"]),
      "rule or mapping ID"
    )

    blocks = list!(Map.get(manifest, "intentional_blocks", []), 0..5000, "intentional_blocks")
    blocks = Enum.map(blocks, &block!/1)
    distinct!(blocks, "intentional block")

    selected =
      Enum.flat_map(routes, & &1["destinations"]) ++
        Enum.map(recipients, & &1["fallback"]) ++ [operator["destination"]]

    %{
      urgency: urgency,
      recipients: owners,
      operator: operator,
      selected: Enum.sort(Enum.uniq(selected)),
      endpoints: Map.new(endpoints),
      mappings: mappings,
      routes: routes,
      batch_hosts: hosts!(Map.get(manifest, "batch_hosts", [])),
      overrides: overrides,
      losses: Enum.map(losses, &normalize_runner!/1),
      blocks: MapSet.new(blocks)
    }
  end

  def block_selector(%{selector: %{"kind" => "health"} = fact}), do: Map.take(fact, @health)
  def block_selector(scope), do: scope.id

  defp block!("runner:" <> runner), do: "runner:" <> Urgency.runner_id!(runner)

  defp block!("coverage:" <> source = id) do
    value!(source)
    id
  end

  defp block!(output) do
    fields!(output, @health)
    Enum.each(@health, &value!(output[&1]))
    normalize_runner!(output)
  end

  defp recipient!(row) do
    fields!(row, ~w(id fallback destinations interrupting))
    id = Urgency.id!(row["id"])
    if id == "default", do: fail!("Recipient default is reserved for installation delivery")
    destinations = list!(row["destinations"], 1..16, "destinations")
    Enum.each(destinations, &Urgency.id!/1)
    distinct!(destinations, "destination")
    interrupting = list!(Map.get(row, "interrupting", []), 0..16, "interrupting")
    check_owned!(row, [row["fallback"] | interrupting])
    {id, Map.put(row, "interrupting", interrupting)}
  end

  defp mapping!(row, owners) do
    fields!(row, ~w(id recipient match))
    validate_identity!(row, owners)
    match = row["match"]

    case match do
      %{"kind" => "health", "runner_id" => _, "source_id" => _} ->
        fields!(match, ["kind" | @health])

        if match["output_key"] && !match["check_key"],
          do: fail!("Output mapping requires check_key")

      %{"kind" => "runner", "runner_id" => _} ->
        fields!(match, ~w(kind runner_id))

      %{"kind" => "coverage", "coverage_source_id" => _} ->
        fields!(match, ~w(kind coverage_source_id))

      _ ->
        fail!("Mapping requires a publisher pair or exact loss scope")
    end

    Map.put(row, "match", selector!(match))
  end

  def host_key(s), do: {s["environment"], s["target_kind"], s["target_key"]}

  defp hosts!(entries) do
    entries = list!(entries, 0..5000, "batch_hosts")

    hosts =
      Map.new(entries, fn row ->
        fields!(row, ~w(environment target_kind target_key host))
        Enum.each(~w(environment target_kind target_key), &value!(row[&1]))
        {host_key(row), Urgency.id!(row["host"])}
      end)

    if map_size(hosts) != length(entries), do: fail!("Duplicate batch target")
    hosts
  end

  defp batching!(%{"batch" => options} = row) do
    fields!(options, ["window_seconds"])
    seconds = Map.get(options, "window_seconds", 30)

    unless seconds in 1..300 and row["match"]["kind"] == "health" and
             row["match"]["urgency"] == "routine" and row["protected"] != true,
           do: fail!("Batching requires an unprotected Routine health route and 1–300 seconds")

    Map.put(row, "batch", %{"window_seconds" => seconds})
  end

  defp batching!(row), do: row

  defp route!(row, owners) do
    fields!(row, ~w(id recipient priority match destinations protected batch))
    owner = validate_identity!(row, owners)

    unless is_integer(row["priority"]) and row["priority"] in -2_147_483_648..2_147_483_647,
      do: fail!("Invalid route priority")

    unless is_boolean(Map.get(row, "protected", false)), do: fail!("Expected boolean protected")
    destinations = list!(row["destinations"], 1..16, "route destinations")
    check_owned!(owner, destinations)
    match = row["match"]

    case match do
      %{"kind" => "health"} ->
        fields!(match, ~w(kind urgency) ++ @health ++ @selectors)

        if Map.has_key?(match, "severity") and match["severity"] not in ~w(WARN CRIT),
          do: fail!("Invalid route severity")

        if match["impact_key"] &&
             !Enum.all?(~w(source_id check_key output_key), &Map.has_key?(match, &1)),
           do: fail!("Impact needs source_id, check_key and output_key")

        if match["condition_key"] && !match["condition_namespace"],
          do: fail!("Condition key needs namespace")

      %{"kind" => "runner"} ->
        fields!(match, ~w(kind urgency runner_id))

      %{"kind" => "coverage"} ->
        fields!(match, ~w(kind urgency coverage_source_id))

      _ ->
        fail!("Invalid route kind")
    end

    if Map.has_key?(match, "urgency") and match["urgency"] not in @levels,
      do: fail!("Invalid route urgency")

    if match["urgency"] == "unspecified",
      do: fail!("Unspecified always uses the recipient fallback")

    row
    |> batching!()
    |> Map.put("destinations", Enum.uniq(destinations))
    |> Map.put("match", selector!(match))
  end

  defp validate_identity!(row, owners) do
    Urgency.id!(row["id"])
    owner!(owners, row["recipient"])
  end

  defp owner!(owners, id), do: owners[id] || fail!("Unknown recipient")

  defp check_owned!(owner, ids) do
    unless Enum.all?(ids, &(&1 in owner["destinations"])),
      do: fail!("Unknown or cross-recipient destination")
  end

  defp selector!(match) do
    Enum.each(Map.values(match), &value!/1)
    normalize_runner!(match)
  end

  defp normalize_runner!(%{"runner_id" => id} = row),
    do: Map.put(row, "runner_id", Urgency.runner_id!(id))

  defp normalize_runner!(row), do: row

  defp value!(value) do
    unless is_binary(value) and byte_size(value) in 1..512 and String.trim(value) != "",
      do: fail!("Expected nonempty selector")
  end

  defp distinct!(values, label) do
    if Enum.uniq(values) != values, do: fail!("Duplicate #{label}")
  end

  defp list!(values, range, label) do
    unless is_list(values) and length(values) in range,
      do: fail!("Expected #{label} array with #{range.first} to #{range.last} entries")

    values
  end

  defp fields!(row, allowed) do
    unless is_map(row) and Map.keys(row) -- allowed == [],
      do: fail!("Expected object containing only #{Enum.join(allowed, ", ")}")
  end

  defp fail!(message), do: raise(ArgumentError, message)
end
