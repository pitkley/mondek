# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Upgrade.GroupReceipts do
  @moduledoc """
  Read-only check for pending 0.0.19 group receipts. Keep the historical
  encoding here independent of changes to the live notification renderer.
  """
  alias Mondek.Repo

  def check! do
    # Page only the job identifiers. Load at most one bounded envelope at a time.
    check_page(nil)
  end

  defp check_page(cursor) do
    jobs =
      Repo.query!(
        """
        SELECT id,(args#>>'{receipt,group}')::uuid FROM oban_jobs
        WHERE state IN ('available','scheduled','executing','retryable')
          AND worker IN ('Mondek.RoutedNotificationWorker','Mondek.NotificationCaseProbe')
          AND args->'receipt' ? 'group' AND ($1::bigint IS NULL OR id>$1)
        ORDER BY id LIMIT 100
        """,
        [cursor]
      ).rows

    for [job, group] <- jobs do
      rows =
        Repo.query!(
          """
          SELECT m.position,m.leader_job_id,m.digest,o.monitoring_incident_id IS NOT NULL,
                 o.projection->'body'
          FROM notification_envelope_members m
          JOIN attempts a ON a.id=m.attempt_id JOIN occurrences o ON o.id=a.occurrence_id
          WHERE m.envelope_id=$1 ORDER BY m.position LIMIT 101
          """,
          [group],
          log: false
        ).rows

      unless complete?(rows, job) do
        raise "Incomplete or inconsistent notification group evidence for job #{job}"
      end
    end

    if length(jobs) == 100, do: check_page(hd(List.last(jobs))), else: :ok
  end

  # Contiguous positions alone cannot detect a missing suffix. The original
  # digest covers the ordered projection bodies, count and envelope kind.
  defp complete?([[0, job, digest, monitoring, _] | _] = rows, job) when length(rows) in 2..100 do
    Enum.with_index(rows)
    |> Enum.all?(fn
      {[position, ^job, ^digest, ^monitoring, body], position} when is_map(body) -> true
      _ -> false
    end) and
      digest ==
        :crypto.hash(
          :sha256,
          Jason.encode!(%{
            "kind" => if(monitoring, do: "interruptions", else: "exact_case"),
            "count" => length(rows),
            "members" => Enum.map(rows, &List.last/1)
          })
        )
  end

  defp complete?(_, _), do: false
end
