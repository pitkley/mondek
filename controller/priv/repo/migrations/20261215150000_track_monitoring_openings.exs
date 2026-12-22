# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.TrackMonitoringOpenings do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE monitoring_openings (
      incident_id uuid NOT NULL REFERENCES monitoring_incidents(id) ON DELETE CASCADE,
      destination_identity text NOT NULL,
      obligation_id uuid NOT NULL UNIQUE REFERENCES notification_obligations(id) ON DELETE CASCADE,
      PRIMARY KEY (incident_id, destination_identity)
    )
    """

    # Preserve the old opening selection. A superseded first notice may
    # have split into two pieces, neither of which can become an opening.
    execute """
    INSERT INTO monitoring_openings (incident_id, destination_identity, obligation_id)
    SELECT DISTINCT ON (i.id, n.destination_identity) i.id, n.destination_identity, n.id
    FROM monitoring_incidents i JOIN occurrences o ON o.monitoring_incident_id = i.id
    JOIN notification_obligations n ON n.id = o.obligation_id
    WHERE i.status = 'open' AND o.kind = 'firing'
      AND (o.status = 'superseded' OR EXISTS (
        SELECT FROM monitoring_notice_members m WHERE m.occurrence_id = o.id))
    ORDER BY i.id, n.destination_identity, o.attention_revision, o.message_version DESC
    """
  end

  def down, do: execute("DROP TABLE monitoring_openings")
end
