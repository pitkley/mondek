# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.BoundFlappingHistory do
  use Ecto.Migration

  def change do
    create table(:flap_summaries, primary_key: false) do
      add :incident_id, references(:incidents, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :recipient, :text, primary_key: true
      add :omitted, :bigint, null: false
      add :last_recovery, :bigint, null: false
    end

    create index(:occurrences, [:incident_id, :attention_revision, :id],
             name: :flap_suppression_history,
             where: "status='suppressed' AND suppression->>'policy'='flapping'"
           )
  end
end
