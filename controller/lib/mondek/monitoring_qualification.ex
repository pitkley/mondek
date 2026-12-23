# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.MonitoringQualification do
  @moduledoc """
  Stage interruptions in independent transactions. The native event and
  policy revision are frozen. Reacquire owner and recipient guards and
  evaluate live controls anew for every page. A failed page can leave an
  earlier page committed, so replay always starts at the beginning and
  reuses existing obligations by interruption and endpoint.
  """
  alias Mondek.Repo

  @messages_per_page 32

  def stage(event, transaction, stage_locked) do
    case Repo.query!(
           """
           SELECT w.owner_id::text, w.policy_revision, w.evidence, s.endpoints
           FROM notification_decision_work w
           JOIN notification_policy_snapshots s ON s.revision=w.policy_revision
           WHERE w.event_id=$1 AND w.kind='monitoring'
           """,
           [Ecto.UUID.dump!(event)]
         ).rows do
      [[owner, revision, %{"facts" => [_ | _] = facts} = evidence, endpoints]] ->
        if Repo.in_transaction?(),
          do: raise(ArgumentError, "Staging interruptions requires independent transactions")

        size = max(1, div(@messages_per_page, max(1, map_size(endpoints))))

        facts
        |> Enum.sort_by(& &1["id"])
        |> Enum.chunk_every(size)
        |> Enum.reduce_while({:ok, []}, fn page, {:ok, acc} ->
          snapshot = [["monitoring", owner, revision, %{evidence | "facts" => page}]]

          case transaction.(event, nil, stage_locked, snapshot) do
            {:ok, rows} -> {:cont, {:ok, Enum.reverse(rows, acc)}}
            {:error, _} = error -> {:halt, error}
          end
        end)
        |> case do
          {:ok, rows} -> {:ok, Enum.reverse(rows)}
          error -> error
        end

      _ ->
        transaction.(event, nil, stage_locked, nil)
    end
  end
end
