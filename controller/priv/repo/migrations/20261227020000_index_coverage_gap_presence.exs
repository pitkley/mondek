# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.IndexCoverageGapPresence do
  use Ecto.Migration

  def change do
    create index(:monitoring_gaps, [:scope_key],
             name: :monitoring_coverage_gap_presence,
             where: "scope_key LIKE 'coverage:%' OR details->>'suppressed_by' IS NOT NULL"
           )
  end
end
