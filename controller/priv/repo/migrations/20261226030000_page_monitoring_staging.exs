# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.PageMonitoringStaging do
  use Ecto.Migration

  def change do
    alter table(:notification_decision_work) do
      add :staging_offset, :integer, null: false, default: 0
      add :staging_pass_version, :bigint
    end
  end
end
