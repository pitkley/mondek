# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.BoundNotificationOmissions do
  use Ecto.Migration

  def change do
    alter table(:notification_omissions) do
      add :created_at, :timestamptz, null: false, default: fragment("clock_timestamp()")
      add :rescued_at, :timestamptz
    end

    execute """
            UPDATE notification_omissions o SET created_at=coalesce(d.finished_at,d.eligible)
            FROM notification_selections d WHERE d.id=o.selection_id
            """,
            "SELECT 1"

    create index(:notification_selections, [:event_id])
    create index(:notification_choice_scopes, [:first_eligible, :id])
    create index(:notification_omissions, [:rescued_at], where: "rescued_at IS NOT NULL")
    create index(:notification_omissions, [:recipient, :destination, :created_at])

    create index(:notification_omissions, [:recipient, :destination],
             where: "state='waiting'",
             name: :waiting_omission_count
           )

    create index(:notification_selections, [:finished_at], where: "finished_at IS NOT NULL")
  end
end
