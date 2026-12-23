# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.IndexMonitoringDispatchAudiences do
  use Ecto.Migration

  def change do
    create index(:occurrences, ["(projection->>'event')", "(projection->>'endpoint')"],
             name: :monitoring_dispatch_audiences,
             where: "monitoring_dispatch_id IS NOT NULL AND projection->>'purpose'='failure'"
           )
  end
end
