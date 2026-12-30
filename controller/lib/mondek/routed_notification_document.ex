# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.RoutedNotificationDocument do
  @moduledoc """
  Project admitted JSON into the existing template vocabulary. This module
  never receives an occurrence, a private manifest or an incident. Only the
  delivery identifier, creation time and public controller origin are added.
  """

  def build(body, id, at, origin) do
    {title, summary, scope} = describe(body)
    burst = body["kind"] == "routine_burst"
    {health, reason} = if burst, do: outcome(body), else: {body["health"], closure(body["kind"])}

    %{
      "version" => 1,
      "notification" => %{
        "id" => id,
        "event" => body["kind"],
        "title" => clean(title, 240),
        "summary" => if(burst, do: summary, else: String.slice(summary, 0, 4000)),
        "created_at" => Mondek.Monitoring.iso(at)
      },
      "incident" => %{
        "id" => get_in(body, ["incident", "id"]),
        "type" => body["incident_type"],
        "url" => String.trim_trailing(origin, "/") <> "/notifications",
        "closure_reason" => reason
      },
      "evidence" => %{
        "health" => body["health"],
        "measured_health" => nil,
        "display_health" => health,
        "source_at" => nil,
        "environment" => nil,
        "target" => nil,
        "scope" => scope,
        "affected_count" => body["count"]
      },
      "notice" => "Open Mondek for current status."
    }
  end

  defp outcome(%{"direction" => "measured_recovery"}), do: {"OK", "Recovered"}
  defp outcome(%{"direction" => "withdrawal"}), do: {"Unknown", "Monitoring withdrawn"}
  defp outcome(%{"direction" => "closure"}), do: {"Unknown", "Closed without confirmed recovery"}

  defp outcome(body) do
    case Enum.uniq(Enum.map(body["members"], & &1["health"])) do
      [one] -> {one, "Open"}
      _ -> {"Mixed WARN and CRIT", "Open"}
    end
  end

  defp describe(%{"kind" => "routine_burst", "direction" => direction, "members" => items} = body) do
    title = if direction == "failure", do: "Service failures", else: elem(outcome(body), 1)

    summary =
      Enum.map_join(items, "\n", fn item ->
        [source | _] = item["contributors"]

        Enum.join(
          [
            item["health"] || title,
            source["check_key"],
            source["output_key"],
            source["source_id"],
            source["runner_id"]
          ],
          " · "
        )
        |> String.replace(~r/[[:cntrl:]]/u, " ")
      end)

    {title, summary, "#{length(items)} services · #{title}"}
  end

  defp describe(%{"kind" => "routing_issues", "count" => count}) do
    {"Notification routing", "Review routing issues in Mondek.", "#{count} routing issues"}
  end

  defp describe(%{"kind" => kind, "members" => members, "count" => count} = body) do
    title =
      cond do
        body["initial"] == true ->
          "Monitoring interruptions (initial page)"

        body["active_count"] ->
          "Monitoring interruptions (#{body["active_count"]} active)"

        kind == "exact_case" ->
          "Related alerts"

        Enum.all?(members, &(&1["kind"] == "withdrawal")) ->
          "Monitoring withdrawn"

        Enum.all?(
          members,
          &(&1["kind"] in ["resolved", "monitoring_restored", "measured_recovery"])
        ) ->
          "Monitoring restored"

        true ->
          "Monitoring interruptions"
      end

    scope = if count > 20, do: "#{count} notifications (20 shown)", else: "#{count} notifications"
    lines = members |> Enum.take(20) |> Enum.map_join("\n", &clean(heading(&1), 180))
    {title, lines, scope}
  end

  defp describe(body) do
    summary =
      [
        cond do
          body["requested_urgency"] ->
            String.capitalize(body["requested_urgency"]) <>
              " requested · " <> String.capitalize(body["urgency"]) <> " selected"

          body["urgency"] in ~w(immediate routine) ->
            "Urgency: " <> body["urgency"]

          true ->
            nil
        end,
        if(body["flap_event"], do: "Flapping: " <> body["flap_event"])
        | Enum.map(body["contributors"], &source/1)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join("\n", &clean(&1, 180))

    {heading(body), summary, body["summary"]}
  end

  defp heading(body) do
    event =
      case body["kind"] do
        "support" -> "Shared condition"
        "firing" -> "Problem"
        "interruption" -> "Monitoring lost"
        "resolved" -> "Closed"
        kind -> kind |> String.replace("_", " ") |> String.capitalize()
      end

    [event, body["health"], body["label"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.join(" · ")
  end

  defp source(%{"kind" => "health"} = s),
    do:
      "Check: #{clean(s["check_key"], 65)} · Output: #{clean(s["output_key"], 55)} · Source: #{clean(s["source_id"], 30)}"

  defp source(%{"kind" => "runner"} = s), do: "Runner: #{s["runner_id"]}"
  defp source(%{"kind" => "coverage"} = s), do: "Coverage: #{s["coverage_source_id"]}"

  defp closure(kind)
       when kind in ~w(resolved closure withdrawal measured_recovery monitoring_restored),
       do: String.replace(kind, "_", " ")

  defp closure(_), do: nil

  defp clean(value, size),
    do: value |> String.replace(~r/[[:cntrl:]\s]+/u, " ") |> String.slice(0, size)
end
