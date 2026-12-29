# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AdmitSourceUrgency do
  use Ecto.Migration

  def change do
    alter table(:assignments) do
      add :urgency_admitted, :boolean, null: false, default: false
      add :check_urgency, :map, null: false, default: %{}
    end
  end
end
