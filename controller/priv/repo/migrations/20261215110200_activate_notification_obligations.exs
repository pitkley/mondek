# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ActivateNotificationObligations do
  use Ecto.Migration

  def up do
    execute "ALTER TABLE occurrences ALTER COLUMN obligation_id SET NOT NULL"

    execute """
    DO $$
    BEGIN
      IF EXISTS (
        SELECT FROM occurrences o FULL JOIN notification_obligations n ON o.id = n.id
        WHERE o.id IS NULL OR n.id IS NULL OR o.obligation_id <> o.id OR o.message_version <> 1
           OR n.destination_identity <> mondek_recipient(o.destination, o.payload)
      ) OR EXISTS (
        SELECT FROM correlation_reservations r
        LEFT JOIN correlation_credits c ON c.occurrence_id = r.occurrence_id
        WHERE r.status = 'reserved' AND (c.epoch IS DISTINCT FROM r.epoch OR c.spent >= c."limit")
      ) THEN
        RAISE EXCEPTION 'notification identity or reserved budget mismatch at cutover';
      END IF;
    END $$
    """

    drop index(:occurrences, [:id], name: :unversioned_messages)

    for name <-
          ~w(occurrences_incident_id_kind_attention_revision_index
                   one_stability_boundary_per_episode_revision occurrences_condition_fact_id_index
                   one_condition_resolution occurrences_monitoring_incident_id_kind_attention_revision_inde) do
      execute "DROP INDEX #{name}"
    end

    create index(:occurrences, [:incident_id, :kind, :attention_revision])
    create index(:occurrences, [:condition_fact_id], where: "condition_fact_id IS NOT NULL")
    create index(:occurrences, [:monitoring_incident_id, :kind, :attention_revision])
  end
end
