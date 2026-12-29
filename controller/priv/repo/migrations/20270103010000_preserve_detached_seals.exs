# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.PreserveDetachedSeals do
  use Ecto.Migration

  def change do
    alter table(:notification_window_members) do
      add :detached_sealed_at, :timestamptz
      add :detached_seal_reason, :text
    end
  end
end
