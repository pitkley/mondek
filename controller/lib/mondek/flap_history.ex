# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.FlapHistory do
  @moduledoc "Compact only terminal, unattempted suppression detail under the assignment lock."
  import Ecto.Query
  alias Mondek.{Incident, Repo}

  @keep 64

  def caption(1), do: "Details for 1 older flapping suppression have been removed."
  def caption(count), do: "Details for #{count} older flapping suppressions have been removed."

  def omitted(stream_id) do
    Repo.one(
      from i in Incident,
        join: s in "flap_summaries",
        on: s.incident_id == i.id,
        where: i.stream_id == ^stream_id,
        select: fragment("coalesce(sum(?),0)::bigint", s.omitted)
    )
  end

  def prune!(limit) do
    # Seek past the newest decisions using the partial index. Never wait for a
    # busy reducer or dispatcher. A concurrent insert can only age these rows.
    ids =
      Repo.query!(
        """
        SELECT old.id FROM incidents i
        JOIN assignments a ON a.id=i.assignment_id
        CROSS JOIN LATERAL (
          SELECT o.id FROM occurrences o
          WHERE o.incident_id=i.id AND o.status='suppressed' AND o.projection IS NULL
            AND o.suppression->>'policy'='flapping'
          ORDER BY o.attention_revision DESC,o.id DESC OFFSET $1
        ) old
        WHERE i.status='open' AND i.condition_incident_id IS NULL
          AND NOT EXISTS (SELECT 1 FROM attempts WHERE occurrence_id=old.id)
          AND NOT EXISTS (SELECT 1 FROM correlation_credits WHERE occurrence_id=old.id)
          AND NOT EXISTS (SELECT 1 FROM correlation_reservations WHERE occurrence_id=old.id)
          AND NOT EXISTS (SELECT 1 FROM oban_jobs WHERE args->>'occurrence_id'=old.id::text
                          AND state NOT IN ('completed','cancelled','discarded'))
        LIMIT $2 FOR UPDATE OF a SKIP LOCKED
        """,
        [@keep, limit]
      ).rows
      |> List.flatten()

    compact(ids)
  end

  defp compact([]), do: 0

  defp compact(ids) do
    # Capture event IDs before the message links cascade. A shared event
    # remains evidence until the final destination has been compacted.
    events =
      Repo.query!(
        """
          SELECT DISTINCT f.event_id FROM notification_event_messages m
          JOIN notification_event_facts f ON m.fact_id=f.id
          WHERE m.occurrence_id=ANY($1::uuid[])
        """,
        [ids]
      ).rows
      |> List.flatten()

    # RETURNING makes retries idempotent. No summary row can grant acceptance.
    [[count]] =
      Repo.query!(
        """
        WITH removed AS (
          DELETE FROM occurrences o USING incidents i
          WHERE o.id=ANY($1::uuid[]) AND o.incident_id=i.id AND i.status='open'
            AND o.status='suppressed' AND o.suppression->>'policy'='flapping'
          RETURNING o.incident_id,mondek_recipient(o.destination,o.payload) AS recipient,
            CASE WHEN o.kind='flapping_recovery' OR o.payload#>>'{flapping,health}'='OK'
                 THEN o.attention_revision ELSE 0 END AS recovery
        ), counted AS (
          INSERT INTO flap_summaries (incident_id,recipient,omitted,last_recovery)
          SELECT incident_id,recipient,count(*),max(recovery) FROM removed GROUP BY 1,2
          ON CONFLICT (incident_id,recipient) DO UPDATE SET
            omitted=flap_summaries.omitted+excluded.omitted,
            last_recovery=greatest(flap_summaries.last_recovery,excluded.last_recovery)
        )
        SELECT count(*) FROM removed
        """,
        [ids]
      ).rows

    Repo.query!(
      """
        DELETE FROM notification_events e WHERE e.id=ANY($1::uuid[])
        AND NOT EXISTS (SELECT FROM occurrences o WHERE o.projection IS NOT NULL AND o.projection->>'event'=e.id::text)
        AND NOT EXISTS (SELECT FROM notification_event_facts f
          JOIN notification_event_messages m ON m.fact_id=f.id WHERE f.event_id=e.id)
        AND NOT EXISTS (SELECT FROM result_streams s WHERE s.id=e.owner_id
          AND s.flap_delivery->>'deferred_event_id'=e.id::text)
      """,
      [events]
    )

    count
  end
end
