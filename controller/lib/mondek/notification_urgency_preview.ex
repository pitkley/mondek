# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationUrgencyPreview do
  @moduledoc """
  Offline examples only. Each fact supplies its hypothetical audience.
  Named paths are fixtures, never evidence of disclosure rights or availability.
  """
  alias Mondek.NotificationUrgency, as: Urgency

  @impact ~w(source_id check_key output_key impact_key)
  @common ~w(id recipients condition)
  @health ~w(source_id check_key output_key severity impact_key check_urgency output_urgency)
  @loss ~w(runner_id coverage_source_id)

  def preview!(project, scenario) do
    policy = Urgency.compile!(project)
    fields!(scenario, ~w(recipients facts))
    recipients = indexed!(scenario["recipients"], "recipient")
    Enum.each(Map.values(recipients), &validate_paths!/1)
    facts = scenario["facts"]
    indexed!(facts, "fact")

    %{
      status: "Preview only · not active",
      audience: "Simulated recipients and paths. Permissions and availability are unchecked.",
      facts: Enum.map(facts, &preview_fact!(policy, &1, recipients))
    }
  end

  defp preview_fact!(policy, fact, recipients) do
    ids = fact["recipients"]

    unless is_list(ids) and length(ids) in 1..16 and Enum.uniq(ids) == ids and
             Enum.all?(ids, &Map.has_key?(recipients, &1)),
           do: invalid!("Each fact needs 1 to 16 distinct known recipients")

    if Map.has_key?(fact, "condition"), do: Urgency.id!(fact["condition"])
    base = Map.take(fact, ~w(id condition) ++ @impact ++ @loss)

    if Map.has_key?(fact, "severity") do
      fields!(fact, @common ++ @health)
      if Map.has_key?(fact, "impact_key"), do: key!(fact["impact_key"])

      choices =
        Urgency.health(
          policy,
          fact,
          Map.get(fact, "check_urgency", %{}),
          Map.get(fact, "output_urgency", %{})
        )

      routes = for id <- ids, do: health_route!(recipients[id], choices, fact)

      Map.merge(base, %{
        "fields" => choices,
        "routes" => routes,
        "severity" => fact["severity"],
        "warnings" => warnings(choices)
      })
    else
      fields!(fact, ["id", "recipients" | @loss])

      routes =
        for id <- ids do
          loss = Urgency.loss(policy, fact, id)
          route(recipients[id], loss.urgency, false) |> Map.put(:loss, loss)
        end

      Map.put(base, "routes", routes)
    end
  end

  defp warnings(%{"warn" => %{urgency: "immediate"}, "crit" => %{urgency: crit}})
       when crit != "immediate",
       do: [
         "WARN is Immediate but CRIT is #{crit}. A failed WARN page may stop retrying on escalation."
       ]

  defp warnings(_), do: []

  defp health_route!(recipient, choices, %{"severity" => severity} = fact)
       when severity in ~w(WARN CRIT) do
    urgency = choices[String.downcase(severity)].urgency
    impact = urgency == "routine" and Map.take(fact, @impact) in Map.get(recipient, "page_on", [])
    route(recipient, urgency, impact)
  end

  defp health_route!(recipient, _, %{"severity" => severity}) when severity in ~w(OK UNKNOWN),
    do: %{recipient: recipient["id"], status: "no_health_page"}

  defp health_route!(_, _, _), do: invalid!("Expected WARN, CRIT, UNKNOWN or OK")

  defp route(recipient, urgency, impact) do
    path =
      cond do
        impact -> "immediate"
        urgency == "unspecified" -> "fallback"
        true -> urgency
      end

    selected = recipient[path]

    result = %{
      recipient: recipient["id"],
      urgency: urgency,
      path: path,
      basis: if(impact, do: "qualified_impact", else: "urgency")
    }

    cond do
      is_nil(selected) ->
        Map.merge(result, %{status: "blocked", reason: "missing_path"})

      path == "immediate" and selected["interrupting"] != true ->
        Map.merge(result, %{status: "blocked", reason: "requires_interrupting_destination"})

      true ->
        Map.merge(result, %{
          status: "direct",
          destination: selected["destination"],
          interrupting: Map.get(selected, "interrupting", false),
          protected: Map.get(selected, "protected", false)
        })
    end
  end

  defp validate_paths!(recipient) do
    fields!(recipient, ~w(id fallback routine immediate page_on))
    unless Map.has_key?(recipient, "fallback"), do: invalid!("Recipient needs a direct fallback")

    for path <- ~w(fallback routine immediate), Map.has_key?(recipient, path) do
      value = recipient[path]
      fields!(value, ~w(destination interrupting protected))
      Urgency.id!(value["destination"])

      for key <- ~w(interrupting protected) do
        unless is_boolean(Map.get(value, key, false)), do: invalid!("Expected boolean path flags")
      end
    end

    impacts = Map.get(recipient, "page_on", [])
    unless is_list(impacts), do: invalid!("Expected page_on array")

    for impact <- impacts do
      fields!(impact, @impact)
      Enum.each(@impact, &key!(impact[&1]))
    end
  end

  defp indexed!(rows, label) when is_list(rows) and rows != [] do
    index =
      Map.new(rows, fn
        %{"id" => id} = row -> {Urgency.id!(id), row}
        _ -> invalid!("Missing #{label} ID")
      end)

    if map_size(index) != length(rows), do: invalid!("Duplicate #{label} ID")
    index
  end

  defp indexed!(_, label), do: invalid!("Expected nonempty #{label} array")

  defp fields!(row, allowed) do
    unless is_map(row) and Map.keys(row) -- allowed == [],
      do: invalid!("Unexpected scenario fields, expected #{Enum.join(allowed, ", ")}")
  end

  defp key!(key) do
    unless is_binary(key) and byte_size(key) in 1..512 and String.trim(key) != "",
      do: invalid!("Invalid impact selector")
  end

  defp invalid!(message), do: raise(ArgumentError, message)
end
