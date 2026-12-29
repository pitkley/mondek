# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.TrackBurstAdmissionTimeouts do
  use Ecto.Migration

  def up do
    execute """
    ALTER TABLE notification_windows ADD COLUMN admission_timeouts timestamptz[]
      CHECK (cardinality(admission_timeouts) <= 3)
    """

    execute """
    CREATE INDEX recent_burst_timeouts ON notification_windows ((admission_timeouts[1]))
      WHERE admission_timeouts IS NOT NULL
    """
  end

  def down do
    execute "ALTER TABLE notification_windows DROP COLUMN admission_timeouts"
  end
end
