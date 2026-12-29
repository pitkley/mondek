# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationComparisonInspection do
  @moduledoc """
  Trusted operator evidence for one page of notification events. Keep the
  original choice separate from the most recent evaluation and from delivery
  receipts. Never include selectors, private endpoints or supporter IDs.
  """
  alias Mondek.{Monitoring, Repo}

  @group_limit 8

  def attach(events) do
    ids = for {{id, _}, _} <- events, uniq: true, do: Ecto.UUID.dump!(id)
    # Fetch compact choices only once per event, including queued work without
    # a generation. A single statement reads the choices and results together.
    rows =
      Repo.query!(
        """
          SELECT w.event_id::text, w.policy_revision, w.evaluated_at,
                 CASE WHEN row_number() OVER (PARTITION BY w.event_id ORDER BY d.recipient)=1
                      THEN w.policy_choices END,
                 d.checked_revision, d.recipient, d.actions, d.gates, p.live
          FROM notification_decision_work w
          JOIN notification_policy_snapshots p ON p.revision=w.policy_revision
          LEFT JOIN notification_decisions d ON d.event_id=w.event_id AND d.active
          WHERE w.event_id=ANY($1::uuid[])
          ORDER BY w.event_id,d.recipient
        """,
        [ids]
      ).rows

    comparisons =
      rows
      |> Enum.chunk_by(&hd/1)
      |> Map.new(fn [[id, revision, at, choices, checked, _, _, _, live] | _] = batch ->
        comparison = %{
          "live" => live,
          "policy_revision" => revision,
          "checked_revision" => checked,
          "evaluated_at" => at && Monitoring.iso(at),
          "status" => if(at, do: choices["status"] || "historical", else: "pending"),
          "reason" => choices["reason"] || diagnosis(batch),
          "recipients" => recipients(choices["actions"] || [], batch)
        }

        {id, comparison}
      end)

    Map.new(events, fn {{id, _} = key, event} ->
      case comparisons[id] do
        nil ->
          {key, event}

        record ->
          {key, Map.put(event, "comparison", record)}
      end
    end)
  end

  defp diagnosis(rows) do
    Enum.find_value(rows, fn
      [_, _, _, _, _, "", _, [gate | _], _] -> gate["reason"]
      _ -> nil
    end)
  end

  defp recipients(actions, rows) do
    original = Enum.group_by(actions, & &1["recipient"])

    active =
      for [_, _, _, _, _, id, results, gates, _] <- rows,
          id not in [nil, ""],
          into: %{},
          do: {id, {results, gates}}

    for recipient <- Enum.sort(Enum.uniq(Map.keys(original) ++ Map.keys(active))) do
      {results, gates} = Map.get(active, recipient, {[], []})
      choices = index(original[recipient] || [])
      current = index(results)

      groups =
        (Map.keys(choices) ++ Map.keys(current))
        |> Enum.uniq()
        |> Enum.frequencies_by(fn id -> {choices[id], current[id]} end)
        |> Enum.sort()
        |> Enum.map(fn {{choice, result}, count} ->
          %{
            "fact_count" => count,
            "choice" => choice,
            "result" =>
              result ||
                %{"status" => "blocked", "reason" => "no_current_grant", "destinations" => []}
          }
        end)

      %{
        "recipient" => recipient,
        "gates" => gates |> Enum.map(& &1["reason"]) |> Enum.uniq() |> Enum.sort(),
        "groups" => Enum.take(groups, @group_limit),
        "more_groups" => length(groups) > @group_limit
      }
    end
  end

  # Join by fact, since a scoped acknowledgement can split an original
  # action into held and direct subsets. Only the counts leave this module.
  defp index(actions) do
    for action <- actions,
        route = %{
          "urgency" => action["preference"]["urgency"],
          "origin" => action["preference"]["origin"],
          "override_id" => action["preference"]["rule_id"],
          "rule_id" => action["rule_id"],
          "status" => action["status"],
          "reason" => action["reason"],
          "protected" => action["protected"],
          "destinations" => action["intended_destinations"]
        },
        route =
          Map.merge(route, Map.take(action["preference"] || %{}, ~w(source_check source_output))),
        route = Map.merge(route, Map.take(action, ["batch"])),
        id <- action["fact_ids"] || [action["fact_id"]],
        into: %{},
        do: {id, route}
  end
end
