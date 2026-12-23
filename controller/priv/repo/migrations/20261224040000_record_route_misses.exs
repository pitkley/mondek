# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordRouteMisses do
  use Ecto.Migration

  def up do
    execute """
    CREATE TABLE notification_route_misses (
      event_id uuid REFERENCES notification_decision_work(event_id) ON DELETE CASCADE,
      fact text NOT NULL,recipient text NOT NULL,reason text NOT NULL,
      immediate boolean NOT NULL,closed boolean NOT NULL DEFAULT false,
      PRIMARY KEY(event_id,fact,recipient))
    """

    execute """
    CREATE TABLE notification_route_releases (
      id uuid PRIMARY KEY,event_id uuid NOT NULL,fact text NOT NULL,
      recipient text NOT NULL,destination text NOT NULL,revision bigint NOT NULL,
      actor text NOT NULL,outcome text NOT NULL,occurrence_id uuid,
      inserted_at timestamptz NOT NULL DEFAULT now())
    """

    execute "CREATE INDEX notification_route_releases_event ON notification_route_releases(event_id,fact)"
  end

  def down, do: execute("DROP TABLE notification_route_releases,notification_route_misses")
end
