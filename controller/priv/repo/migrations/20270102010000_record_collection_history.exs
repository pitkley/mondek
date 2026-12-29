# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordCollectionHistory do
  use Ecto.Migration

  # Existing rows have no reliable event times. Leave those events unknown.
  def change do
    alter table(:notification_windows) do
      add :sealed_at, :timestamptz
      add :seal_reason, :text
    end

    alter table(:notification_window_members) do
      add :first_joined_at, :timestamptz
      add :released_at, :timestamptz
      add :release_reason, :text
    end

    alter table(:notification_bursts) do
      add :queued_at, :timestamptz
      add :picked_up_at, :timestamptz
    end
  end
end
