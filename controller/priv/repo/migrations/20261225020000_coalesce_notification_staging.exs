# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.CoalesceNotificationStaging do
  use Ecto.Migration

  def change do
    alter table(:notification_decision_work) do
      add :staging_job, :bigint
      add :staging_version, :bigint, null: false, default: 0
    end
  end
end
