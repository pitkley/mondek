# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AuditNotificationRescues do
  use Ecto.Migration

  def change do
    create table(:notification_rescues) do
      add :omission_id, :bigint, null: false
      add :selection_id, :bigint, null: false
      add :event_id, :uuid, null: false
      add :episode, :uuid, null: false
      add :actor, :text, null: false
      add :recipient, :text, null: false
      add :destination, :text, null: false
      add :inserted_at, :timestamptz, null: false, default: fragment("clock_timestamp()")
    end

    create unique_index(:notification_rescues, [:omission_id])
    create index(:notification_rescues, [:inserted_at])
  end
end
