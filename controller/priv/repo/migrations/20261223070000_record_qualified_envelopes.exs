# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordQualifiedEnvelopes do
  use Ecto.Migration

  def change do
    create table(:notification_envelope_members, primary_key: false) do
      add :attempt_id, references(:attempts, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :envelope_id, :uuid, null: false
      add :position, :integer, null: false
      add :digest, :binary, null: false
    end

    create unique_index(:notification_envelope_members, [:envelope_id, :position])
  end
end
