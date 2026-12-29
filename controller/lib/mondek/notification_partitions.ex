# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationPartitions do
  @moduledoc """
  Offline comparison of qualified failure facts. Inputs and results are private
  controller data, never a provider request or permission to dispatch.

  One call uses a single pinned project generation. A set is one native episode
  and an explicit set of event IDs. Duplicate snapshots must agree. Independent
  sets, direct obligations and choice groups never borrow one another's votes.
  """
  alias Mondek.{NotificationChoices, NotificationDecision}

  def plan(generation, pinned, current, sets, available)
      when is_integer(generation) and generation >= 0 do
    sets
    |> Enum.group_by(&identity!(&1, generation), & &1.facts)
    |> Enum.sort()
    |> Enum.map(fn {identity, batches} ->
      facts = batches |> List.flatten() |> canonical!()
      rows = NotificationDecision.compare(pinned, current, facts, available)
      build(identity, rows, facts, pinned)
    end)
  end

  defp identity!(%{kind: kind, episode_id: episode, event_ids: [_ | _] = ids}, generation)
       when kind in [:individual, :condition] and is_binary(episode) and episode != "" do
    unless Enum.all?(ids, &(is_binary(&1) and &1 != "")),
      do: raise(ArgumentError, "Missing event identity")

    {generation, kind, episode, Enum.sort(Enum.uniq(ids))}
  end

  defp identity!(_, _), do: raise(ArgumentError, "Expected a failure episode and event IDs")

  defp canonical!(facts) do
    facts
    |> Enum.map(fn fact ->
      unless is_binary(fact["id"]) and fact["id"] != "" and
               Enum.all?(fact["supporters"], fn s ->
                 s["selector"]["kind"] == "health" and
                   (s["severity"] || fact["severity"]) in ~w(WARN CRIT)
               end),
             do: raise(ArgumentError, "Expected qualified health failure facts")

      pins = Enum.sort(Enum.uniq(fact["supporters"]))

      keys =
        Enum.uniq_by(
          pins,
          &{&1["id"], &1["severity"] || fact["severity"], &1["impact_key"] || fact["impact_key"]}
        )

      if length(keys) != length(pins),
        do: raise(ArgumentError, "Conflicting snapshots for one supporter")

      Map.put(fact, "supporters", pins)
    end)
    |> Enum.uniq()
    |> Enum.sort_by(& &1["id"])
    |> then(fn unique ->
      if length(unique) != length(Enum.uniq_by(unique, & &1["id"])),
        do: raise(ArgumentError, "Conflicting snapshots for one fact")

      unique
    end)
  end

  defp build(identity, rows, facts, pinned) do
    by_id = Map.new(facts, &{&1["id"], &1})
    by_row = Map.new(rows, &{&1.fact_id, &1})

    groups =
      for row <- rows,
          menu <- row.choice_groups,
          menu.decision_required,
          do: {row.fact_id, with_batch(menu, row.actions)}

    owned =
      for {id, menu} <- groups,
          send <- menu.fallback,
          into: MapSet.new(),
          do: {id, send.recipient, send.destination}

    direct =
      for row <- rows,
          a <- row.actions,
          a.status == "direct",
          d <- a.destinations,
          {row.fact_id, a.recipient, d} not in owned,
          do: {native(a, d), row.fact_id}

    fixed =
      direct
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.sort()
      |> Enum.map(fn {send, ids} -> Map.merge(send, links(identity, ids, by_id)) end)

    grants =
      Map.new(Map.get(pinned || %{}, :choice_groups, []), fn group ->
        {group["id"], Enum.sort(Enum.map(group["selectable"], &Map.delete(&1, "id")))}
      end)

    decisions =
      groups
      |> Enum.group_by(fn {_, m} ->
        # A second label for the same shared menu must not reissue a page
        # omitted by the first. Keep distinct disclosure grants independent.
        scope = if elem(identity, 1) == :condition, do: grants[m.id], else: m.id
        {scope, effects(m)}
      end)
      |> Enum.map(fn {_, entries} ->
        ids = Enum.map(entries, &elem(&1, 0))
        group_ids = entries |> Enum.map(fn {_, m} -> m.id end) |> Enum.uniq() |> Enum.sort()
        {_, primary} = Enum.min_by(entries, fn {_, m} -> {m.severity != "CRIT", m.id} end)
        menu = Map.drop(primary, [:severity, :impact_key]) |> Map.put(:group_ids, group_ids)
        # Bind the vote to the visible contributions, never to hidden peers.
        owners = MapSet.new(menu.fallback, & &1.recipient)

        scope =
          for id <- Enum.sort(ids) do
            action = Enum.find(by_row[id].actions, &(&1.recipient in owners))

            pins =
              for s <- by_id[id]["supporters"],
                  s["id"] in action.gate_supporter_ids,
                  do:
                    Map.take(
                      s,
                      ~w(id incident_id context_generation context_fingerprint severity impact_key eligible)
                    )

            {id, Map.take(by_id[id], ~w(severity impact_key)), Enum.sort(pins)}
          end

        key =
          {identity, menu.id,
           :crypto.hash(:sha256, :erlang.term_to_binary({menu, scope}, [:deterministic]))}

        Map.merge(menu, links(identity, ids, by_id))
        |> Map.merge(%{key: key, support: scope})
      end)
      |> Enum.sort_by(& &1.key)

    # Several distinct scopes may reference the same physical action. Do
    # not let one scope's omission remove another scope's direct obligation.
    fixed_sources =
      for send <- fixed,
          do: {Map.drop(send, [:fact_ids, :covered_warning_ids]), :direct, send.fact_ids}

    optional_sources =
      for menu <- decisions,
          option <- [fallback(menu) | menu.alternatives],
          send <- option.sends,
          do: {send, {menu.key, option.id}, menu.fact_ids}

    actions =
      (fixed_sources ++ optional_sources)
      |> Enum.group_by(fn {send, _, _} -> {send.recipient, send.destination, send.urgency} end)
      |> Enum.sort()

    %{
      identity: identity,
      comparisons: rows,
      direct: fixed,
      decisions: decisions,
      actions: actions,
      levels: Map.new(facts, &{&1["id"], Map.take(&1, ~w(severity impact_key))})
    }
  end

  # Option IDs and list ordering are local to the authoring group. Where
  # effects agree, use the critical group's labels for the single decision.
  @doc false
  def effects(menu) do
    alternatives =
      for option <- menu.alternatives do
        {Enum.sort(option.sends), Enum.sort(option.omissions)}
      end

    {Enum.sort(menu.selectable), Enum.sort(menu.fallback), Enum.sort(alternatives)}
  end

  defp native(action, destination) do
    Map.put(NotificationChoices.original(action, destination), :batch, action[:batch])
  end

  # Preserve grouping hints until we know which paths were selected.
  defp with_batch(menu, actions) do
    baseline = MapSet.new(menu.fallback, & &1.destination)

    originals =
      for a <- actions, d <- a.destinations, d in baseline, into: %{}, do: {d, native(a, d)}

    attach = fn send -> Map.get(originals, send.destination, Map.put(send, :batch, nil)) end
    alternatives = for a <- menu.alternatives, do: %{a | sends: Enum.map(a.sends, attach)}
    %{menu | fallback: Enum.map(menu.fallback, attach), alternatives: alternatives}
  end

  defp fallback(menu) do
    %{id: "fallback", sends: menu.fallback, omissions: []}
  end

  # Coverage is prospective. A held critical, a separate impact, a different
  # selected delivery class cannot discharge a warning.
  defp links({_, kind, _, _}, ids, by_id) do
    ids = Enum.sort(ids)

    severity = fn level ->
      for id <- ids, f = by_id[id], is_nil(f["impact_key"]), f["severity"] == level, do: id
    end

    coverage = if kind == :condition and severity.("CRIT") != [], do: severity.("WARN"), else: []
    %{fact_ids: ids, covered_warning_ids: coverage}
  end

  @doc "Resolve exactly one reviewed outcome per partition. Missing or invalid votes use the whole fallback."
  def resolve(plan, votes) do
    for set <- plan do
      selections =
        for menu <- set.decisions do
          selected = Enum.find(menu.alternatives, &(&1.id == Map.get(votes, menu.key)))
          outcome = selected || fallback(menu)
          %{key: menu.key, fact_ids: menu.fact_ids, id: outcome.id, omissions: outcome.omissions}
        end

      chosen = MapSet.new(selections, &{&1.key, &1.id}) |> MapSet.put(:direct)

      sends =
        for {_, paths} <- set.actions,
            selected = Enum.filter(paths, fn {_, source, _} -> source in chosen end),
            selected != [],
            do: combine(selected, set)

      %{identity: set.identity, sends: sends, selections: selections}
    end
  end

  defp combine([{first, _, _} | _] = paths, set) do
    ids = for {_, _, facts} <- paths, id <- facts, uniq: true, do: id

    audit =
      for {send, source, facts} <- paths,
          do: %{source: source, fact_ids: facts, requested_urgency: send.requested_urgency}

    protected = Enum.any?(paths, fn {s, _, _} -> s.protected end)

    compatible =
      Enum.all?(paths, fn {s, _, _} -> s.exact_case_eligible and s.batch == first.batch end)

    group = not protected and compatible
    requested = audit |> Enum.map(& &1.requested_urgency) |> Enum.uniq() |> Enum.sort()
    text = Enum.map_join(requested, " and ", &String.capitalize/1)

    first
    |> Map.merge(links(set.identity, ids, set.levels))
    |> Map.merge(%{
      sources: audit,
      protected: protected,
      exact_case_eligible: group,
      batch: if(group, do: first.batch),
      batch_window_seconds: if(group, do: first.batch_window_seconds),
      requested_urgency: if(length(requested) == 1, do: hd(requested), else: "mixed"),
      receiver_text: "#{text} requested · #{String.capitalize(first.urgency)} selected"
    })
  end
end
