# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordMonitoringInterruptions do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE monitoring_interruptions (
      gap_id uuid PRIMARY KEY,
      incident_id uuid NOT NULL REFERENCES monitoring_incidents(id) ON DELETE CASCADE,
      member jsonb NOT NULL,
      evidence jsonb
    )
    """

    create index(:monitoring_interruptions, [:incident_id])

    # Position is the one-based order in the logical batch, including members
    # beyond the display limit. NULL means covered by episode coalescing only.
    execute """
    CREATE TABLE monitoring_notice_members (
      occurrence_id uuid NOT NULL REFERENCES occurrences(id) ON DELETE CASCADE,
      gap_id uuid NOT NULL REFERENCES monitoring_interruptions(gap_id) ON DELETE CASCADE,
      position integer CHECK (position > 0),
      PRIMARY KEY (occurrence_id, gap_id),
      UNIQUE (occurrence_id, position)
    )
    """

    create index(:monitoring_notice_members, [:gap_id])

    execute """
    INSERT INTO monitoring_interruptions (incident_id,gap_id,member)
    SELECT i.id,g.identity,g.details || jsonb_build_object(
      'key',g.key,
      'since_at',to_char(g.since_at,'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
      'ready_at',to_char(g.ready_at,'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'))
    FROM monitoring_incidents i JOIN monitoring_gaps g ON g.scope_key=i.scope_key
    WHERE i.status='open' AND g.identity=ANY(i.active_gap_ids)
    """

    # Zero links is the legacy marker. Keep revision-based gating unless the
    # entire message and the live revision agree, including original starts.
    execute """
    WITH live AS (
      SELECT m.*,g.notice_revision,
             count(*) OVER (PARTITION BY m.incident_id,g.notice_revision) AS total
      FROM monitoring_interruptions m JOIN monitoring_gaps g ON g.identity=m.gap_id
    ), matched AS (
      SELECT o.id,l.gap_id,s.pos,l.total
      FROM occurrences o JOIN live l ON l.incident_id=o.monitoring_incident_id
        AND l.notice_revision=o.attention_revision
      CROSS JOIN LATERAL jsonb_array_elements(
        CASE WHEN jsonb_typeof(o.payload->'member_snapshot')='array'
             THEN o.payload->'member_snapshot' ELSE '[]'::jsonb END
      ) WITH ORDINALITY AS s(item,pos)
      WHERE o.kind='firing' AND o.status <> 'superseded'
        AND o.payload->>'member_count'=l.total::text
        AND jsonb_array_length(o.payload->'member_snapshot')=l.total
        AND s.item->>'key'=l.member->>'key'
        AND s.item->>'since_at'=l.member->>'since_at'
    )
    INSERT INTO monitoring_notice_members(occurrence_id,gap_id,position)
    SELECT id,gap_id,pos FROM matched WHERE id IN
      (SELECT id FROM matched GROUP BY id,total HAVING count(DISTINCT gap_id)=total AND count(*)=total)
    """
  end

  def down do
    drop table(:monitoring_notice_members)
    drop table(:monitoring_interruptions)
  end
end
