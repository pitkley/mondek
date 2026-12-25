# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.NotificationBatchPolicy do
  @moduledoc "Private grouping hints for reviewed Routine routes. Never grants access."
  alias Mondek.NotificationProject

  def resolve(%{batch: b} = action, project) do
    key = NotificationProject.host_key(b)

    Map.put(action, :batch, %{
      "rule" => action.rule_id,
      "host" => project.batch_hosts[key],
      "environment" => b["environment"],
      "window_seconds" => b["window_seconds"]
    })
  end

  def resolve(action, _), do: action

  def renderer(%{destinations: entries} = file, id) do
    case entries[id] do
      %{type: :webhook} ->
        hook = file.webhook.destinations[id]
        {hook.batch_renderer, hook.timeout_ms}

      %{type: :smtp, to: to} ->
        {"email", file.smtp[to][:timeout_ms]}

      _ ->
        {"missing", nil}
    end
  end

  def renderer(_, _), do: {"missing", nil}

  def byte_limit("teams"), do: 24_000
  def byte_limit(renderer) when renderer in ~w(json email), do: 262_144
  def byte_limit(_), do: nil

  def preview(review, project, scopes, file) do
    if Enum.any?(project.routes, &Map.has_key?(&1, "batch")) or map_size(project.batch_hosts) > 0 do
      publishers =
        scopes
        |> Enum.filter(&(&1.selector["kind"] == "health"))
        |> Enum.group_by(
          &NotificationProject.host_key(&1.selector),
          &{&1.selector["runner_id"], &1.selector["source_id"]}
        )

      intervals = Map.new(scopes, &{&1.id, Map.get(&1, :interval_seconds)})

      rows =
        for row <- review.rows do
          interval = intervals[row.scope]
          key = NotificationProject.host_key(row.selector)

          actions =
            Enum.map(row.actions, &explain(resolve(&1, project), interval, file, row.selector))

          Map.merge(row, %{
            actions: actions,
            interval_seconds: interval,
            shared_target:
              not is_nil(project.batch_hosts[key]) and
                length(Enum.uniq(publishers[key] || [])) > 1
          })
        end

      Map.merge(review, %{
        rows: rows,
        batching: %{
          live_apply: false,
          unmapped_targets: Enum.count(publishers, fn {key, _} -> !project.batch_hosts[key] end),
          unused_mappings: map_size(Map.drop(project.batch_hosts, Map.keys(publishers))),
          warnings: [
            "Preview and comparison only. Live apply is unavailable.",
            "Matching targets share a host across publishers, including future matches.",
            "Staggered execution, sustain and receiver queues can split or delay summaries."
          ]
        }
      })
    else
      review
    end
  end

  defp explain(%{batch: b} = a, interval, file, s) do
    paths =
      for id <- a.destinations, into: %{} do
        {kind, timeout} = renderer(file, id)

        reason =
          cond do
            s["condition_key"] -> "shared_condition"
            !b["host"] -> "missing_host"
            kind in ["custom", "missing"] -> "unsupported_renderer"
            true -> nil
          end

        {id,
         %{
           bypass: reason,
           renderer: kind,
           byte_limit: byte_limit(kind),
           retry_may_not_fit: is_integer(timeout) and timeout >= 29000
         }}
      end

    Map.put(
      a,
      :batch,
      Map.merge(b, %{
        "paths" => paths,
        "bypass" => a.reason,
        "interval_exceeds_window" => is_number(interval) and interval > b["window_seconds"]
      })
    )
  end

  defp explain(a, _, _, _), do: Map.put(a, :batch, %{"bypass" => a.reason || "no_batch_rule"})
end
