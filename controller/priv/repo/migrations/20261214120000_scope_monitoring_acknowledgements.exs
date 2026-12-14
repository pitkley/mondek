# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ScopeMonitoringAcknowledgements do
  use Ecto.Migration

  def change do
    alter table(:monitoring_incidents) do
      add :active_gap_ids, {:array, :uuid}
      add :covered_gap_ids, {:array, :uuid}
      add :acknowledgement_scope, :text, default: "episode", null: false
    end

    alter table(:monitoring_gaps) do
      add :notice_revision, :bigint, default: 1, null: false
    end

    alter table(:controls) do
      add :loss_scope, :text
      add :loss_gap_ids, {:array, :uuid}
    end
  end
end
