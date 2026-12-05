# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AddOperatorSessions do
  use Ecto.Migration

  def change do
    alter table(:configuration_revisions) do
      add :actor, :string
    end

    create table(:operator_sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :digest, :binary, null: false
      add :provider, :string, null: false
      add :issuer, :text, null: false
      add :subject, :text, null: false
      add :configuration, :binary, null: false
      add :expires, :bigint, null: false
    end

    create unique_index(:operator_sessions, [:digest])
    create index(:operator_sessions, [:expires])
  end
end
