# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordContextReassessments do
  use Ecto.Migration

  def change do
    create table(:context_reassessments, primary_key: false) do
      add :kind, :string, primary_key: true
      add :episode_id, :uuid, primary_key: true
      add :scope, :text, primary_key: true

      add :event_id,
          references(:notification_decision_work,
            column: :event_id,
            type: :uuid,
            on_delete: :delete_all
          ),
          null: false

      add :revision, :bigint, null: false, default: 0
      add :last_transition_id, :bigint
      add :unknown_at, :utc_datetime_usec
      add :changed_at, :utc_datetime_usec
    end

    create index(:context_reassessments, [:event_id])
  end
end
