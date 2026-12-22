# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.LinkWholeMonitoringEvents do
  use Ecto.Migration

  def up do
    alter table(:notification_decisions) do
      add :whole_event, :boolean, null: false, default: false
    end

    rename table(:notification_decision_facts), to: table(:notification_decision_fact_links)

    execute """
    CREATE VIEW notification_decision_facts AS
    SELECT d.id AS decision_id,f.id AS fact_id
    FROM notification_decisions d JOIN notification_event_facts f USING(event_id)
    WHERE d.whole_event
    UNION ALL
    SELECT l.decision_id,l.fact_id
    FROM notification_decision_fact_links l JOIN notification_decisions d ON d.id=l.decision_id
    WHERE NOT d.whole_event
    """
  end

  def down do
    execute """
    INSERT INTO notification_decision_fact_links(decision_id,fact_id)
    SELECT d.id,f.id FROM notification_decisions d JOIN notification_event_facts f USING(event_id)
    WHERE d.whole_event ON CONFLICT DO NOTHING
    """

    execute "DROP VIEW notification_decision_facts"
    rename table(:notification_decision_fact_links), to: table(:notification_decision_facts)

    alter table(:notification_decisions) do
      remove :whole_event
    end
  end
end
