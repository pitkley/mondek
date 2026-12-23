# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordRoutingHealth do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_routing_health(
      singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
      next_scan timestamptz NOT NULL DEFAULT now(),
      state jsonb NOT NULL DEFAULT '{}')
    """

    execute "INSERT INTO notification_routing_health DEFAULT VALUES"
  end

  def down, do: execute("DROP TABLE notification_routing_health")
end
