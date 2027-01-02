# Copyright 2027 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.AddCaseCoverage do
  use Ecto.Migration

  def change do
    alter table(:correlation_automation_rules) do
      add :coverage_seconds, :integer
    end

    create constraint(:correlation_automation_rules, :bounded_case_coverage,
             check: "coverage_seconds BETWEEN 0 AND 86400"
           )

    alter table(:correlation_memberships) do
      add :coverage, :map
    end
  end
end
