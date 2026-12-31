# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.PublishNotificationProviders do
  use Ecto.Migration

  def change do
    create table(:notification_provider_publications, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :revision, references(:notification_policy_snapshots, column: :revision, type: :bigint),
        null: false

      add :profile_stamp, :binary, null: false
      add :published_at, :timestamptz, null: false, default: fragment("clock_timestamp()")
      add :published_by, :text, null: false
      add :withdrawn_at, :timestamptz
      add :withdrawn_by, :text
    end

    create unique_index(:notification_provider_publications, [:revision])

    create unique_index(:notification_provider_publications, ["(true)"],
             name: :one_notification_provider,
             where: "withdrawn_at IS NULL"
           )

    create constraint(:notification_provider_publications, :notification_provider_withdrawal,
             check: "(withdrawn_at IS NULL) = (withdrawn_by IS NULL)"
           )

    create table(:notification_menu_approvals, primary_key: false) do
      add :publication, references(:notification_provider_publications, type: :uuid),
        primary_key: true

      add :stamp, :binary, primary_key: true
    end

    alter table(:notification_choice_scopes) do
      add :consumed, :map
    end

    alter table(:notification_selections) do
      add :material_stamp, :binary
      add :control_stamp, :binary
    end
  end
end
