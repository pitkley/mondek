# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.MonitoringDispatch do
  use Ecto.Migration

  def change do
    create index(:notification_envelope_members, [:leader_job_id, :retry_at],
             where: "retry_at IS NOT NULL"
           )

    alter table(:occurrences) do
      add :monitoring_dispatch_id, :bigint
    end

    create index(:occurrences, [:monitoring_dispatch_id],
             where: "monitoring_dispatch_id IS NOT NULL"
           )

    create index(:occurrences, ["(coalesce(projection->>'stage_event',projection->>'event'))"],
             name: :monitoring_ready_event,
             where:
               "monitoring_incident_id IS NOT NULL AND projection IS NOT NULL AND monitoring_dispatch_id IS NULL AND status='pending'"
           )
  end
end
