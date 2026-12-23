# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ReviewLegacyRecoveries do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_legacy_recoveries (
      occurrence_id uuid REFERENCES occurrences(id) ON DELETE CASCADE,
      action text NOT NULL CHECK (action IN ('recover','abandon')),
      actor text NOT NULL,
      policy_revision bigint NOT NULL REFERENCES notification_policy_snapshots(revision),
      projection jsonb,
      inserted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
      PRIMARY KEY (occurrence_id, action),
      CHECK ((action='recover') = (projection IS NOT NULL))
    )
    """

    execute """
    CREATE TRIGGER immutable_legacy_resolution BEFORE UPDATE ON notification_legacy_recoveries
    FOR EACH ROW EXECUTE FUNCTION mondek_immutable_obligation()
    """

    create index(:occurrences, [:condition_incident_id, :monitoring_incident_id],
             name: :unsent_legacy_openings,
             where:
               "projection IS NULL AND kind='firing' AND (condition_incident_id IS NOT NULL OR monitoring_incident_id IS NOT NULL) AND status IN ('pending','retrying','delivering','exhausted')"
           )
  end

  def down do
    drop index(:occurrences, [:condition_incident_id, :monitoring_incident_id],
           name: :unsent_legacy_openings
         )

    drop table(:notification_legacy_recoveries)
  end
end
