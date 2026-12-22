# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AuditNotificationTests do
  use Ecto.Migration

  def change do
    create table(:notification_tests, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :destination_id, :text, null: false
      add :generation, :bigint, null: false
      add :actor, :text, null: false
      add :status, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:notification_tests, [:inserted_at])
  end
end
