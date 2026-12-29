# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordOversizedSingletons do
  use Ecto.Migration

  def change do
    alter table(:notification_window_members) do
      add :oversized, :boolean, null: false, default: false
    end
  end
end
