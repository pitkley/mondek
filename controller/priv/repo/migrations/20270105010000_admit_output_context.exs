# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AdmitOutputContext do
  use Ecto.Migration

  def change do
    alter table(:assignments) do
      add :context_admitted, :boolean, null: false, default: false
    end
  end
end
