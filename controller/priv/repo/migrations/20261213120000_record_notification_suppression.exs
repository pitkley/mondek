# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.RecordNotificationSuppression do
  use Ecto.Migration

  def up do
    alter table(:occurrences) do
      add :suppression, :map
    end

    # Legacy suppressed occurrences have an explicit decision and no delivery
    # credit or attempt. Never infer suppression from an obsolete incident.
    execute """
    UPDATE occurrences AS o SET status = 'suppressed',
      suppression = jsonb_build_object(
        'policy', 'flapping',
        'reason', CASE WHEN o.kind='resolved' THEN 'recovery' ELSE 'repeat_failure' END,
        'episode_id', o.payload->'flapping'->'episode_id')
    WHERE o.status = 'superseded' AND o.incident_id IS NOT NULL AND o.delivered_at IS NULL
      AND o.kind IN ('firing', 'update', 'resolved')
      AND o.payload->'flapping' @> '{"suppressed":true,"mode":"suppress_repeats","event":"active"}'
      AND o.payload->'flapping'->>'episode_id' ~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
      AND NOT EXISTS (SELECT 1 FROM attempts t WHERE t.occurrence_id = o.id)
      AND NOT EXISTS (SELECT 1 FROM correlation_credits c WHERE c.occurrence_id = o.id)
    """

    create constraint(:occurrences, :suppression_decision,
             check: """
             (status = 'suppressed' AND suppression IS NOT NULL AND delivered_at IS NULL
              AND jsonb_typeof(suppression) = 'object'
              AND suppression ?& ARRAY['policy', 'reason', 'episode_id'])
             OR (status <> 'suppressed' AND suppression IS NULL)
             """
           )

    replace_indexes("'delivered','superseded','suppressed'")
  end

  def down do
    drop constraint(:occurrences, :suppression_decision)
    execute "UPDATE occurrences SET status = 'superseded' WHERE status = 'suppressed'"

    alter table(:occurrences) do
      remove :suppression
    end

    replace_indexes("'delivered','superseded'")
  end

  defp replace_indexes(terminal) do
    drop index(:occurrences, [:inserted_at], name: :occurrences_terminal_order)
    drop index(:occurrences, [:inserted_at, :id], name: :occurrences_unresolved_order)

    create index(:occurrences, [:inserted_at],
             name: :occurrences_terminal_order,
             where: "status IN (#{terminal})"
           )

    create index(:occurrences, [:inserted_at, :id],
             name: :occurrences_unresolved_order,
             where: "status NOT IN (#{terminal})"
           )
  end
end
