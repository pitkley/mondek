# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AuditNotificationExhaustion do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_exhaustion_actions (
      occurrence_id uuid REFERENCES occurrences(id) ON DELETE CASCADE,
      epoch integer NOT NULL CHECK (epoch > 0),
      spent integer NOT NULL CHECK (spent >= 0),
      action text NOT NULL CHECK (action IN ('retry','abandon')),
      actor text NOT NULL,
      new_budget integer NOT NULL,
      policy_revision bigint NOT NULL REFERENCES notification_policy_snapshots(revision),
      inserted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
      PRIMARY KEY (occurrence_id, epoch),
      CHECK ((action='retry' AND new_budget > 0) OR (action='abandon' AND new_budget=0))
    )
    """

    execute """
    CREATE TRIGGER immutable_exhaustion_action BEFORE UPDATE ON notification_exhaustion_actions
    FOR EACH ROW EXECUTE FUNCTION mondek_immutable_obligation()
    """
  end

  def down, do: drop(table(:notification_exhaustion_actions))
end
