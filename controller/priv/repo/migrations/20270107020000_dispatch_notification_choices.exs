# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.DispatchNotificationChoices do
  use Ecto.Migration

  def change do
    alter table(:notification_selections) do
      add :provider_revision, :uuid
      add :request_id, :uuid
      add :started_at, :timestamptz
      add :finished_at, :timestamptz
      add :result, :text
    end

    create unique_index(:notification_selections, [:request_id], where: "request_id IS NOT NULL")

    create index(:notification_selections, [:deadline, :id],
             name: :notification_waiting_choices,
             where: "outcome IS NULL AND started_at IS NULL"
           )

    create constraint(:notification_selections, :notification_dispatch_identity,
             check: "(request_id IS NULL) = (started_at IS NULL)"
           )
  end
end
