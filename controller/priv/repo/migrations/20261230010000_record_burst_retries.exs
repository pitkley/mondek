# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordBurstRetries do
  use Ecto.Migration

  def up do
    execute """
    ALTER TABLE notification_bursts ADD COLUMN retry_at timestamptz,
      ADD COLUMN retry_id uuid UNIQUE, ADD COLUMN retried_at timestamptz,
      ADD COLUMN fallback_at timestamptz, ADD COLUMN possible_duplicate boolean NOT NULL DEFAULT false
    """

    execute """
    ALTER TABLE notification_burst_links DROP CONSTRAINT notification_burst_links_pkey,
      ADD COLUMN call_number smallint NOT NULL DEFAULT 1 CHECK(call_number IN (1,2)),
      ADD PRIMARY KEY(burst_id,call_number,position)
    """

    execute "CREATE INDEX notification_window_cleanup ON notification_windows(closes_at,id) WHERE state IN ('empty','sealed')"
  end

  def down do
    execute "DROP INDEX notification_window_cleanup"

    execute "ALTER TABLE notification_burst_links DROP CONSTRAINT notification_burst_links_pkey, DROP COLUMN call_number, ADD PRIMARY KEY(burst_id,position)"

    execute "ALTER TABLE notification_bursts DROP COLUMN retry_at,DROP COLUMN retry_id,DROP COLUMN retried_at,DROP COLUMN fallback_at,DROP COLUMN possible_duplicate"
  end
end
