# Copyright 2026 Pit Kleyersburg <pitkley@googlemail.com>
# SPDX-License-Identifier: Apache-2.0
defmodule Mondek.Repo.Migrations.ScopeNotificationReceipts do
  use Ecto.Migration

  # Derive identity from immutable snapshots, including already queued work.
  # A webhook ID may be repointed to a different URL.
  def up do
    execute """
    CREATE FUNCTION mondek_recipient(text, jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE AS $$
      SELECT encode(sha256(convert_to($1 || chr(10) ||
        coalesce($2#>>'{webhook_delivery,destination_hash}', ''), 'UTF8')), 'hex')
    $$
    """

    indexes(", mondek_recipient(destination,payload)")

    # An old episode had a single severity/impact snapshot. Only carry it
    # forward when accepted evidence identifies one unambiguous recipient.
    execute """
    WITH owners AS (
      SELECT s.id, min(mondek_recipient(o.destination,o.payload)) AS recipient
      FROM result_streams s JOIN incidents i ON i.stream_id=s.id
      JOIN occurrences o ON o.incident_id=i.id
      WHERE s.flap_delivery ? 'highest'
        AND (o.payload#>>'{flapping,episode_id}'=s.flap_delivery->>'episode_id'
             OR (i.id::text=s.flap_delivery->>'incident_id' AND NOT o.payload ? 'flapping'))
        AND o.kind IN ('firing','update','flapping_started','flapping_ended')
        AND coalesce(o.payload#>>'{flapping,health}',o.payload->>'health') IN ('WARN','CRIT')
        AND EXISTS (SELECT 1 FROM attempts t WHERE t.occurrence_id=o.id AND t.status='accepted')
      GROUP BY s.id
      HAVING count(DISTINCT mondek_recipient(o.destination,o.payload))=1
        AND bool_or(o.payload->>'health'=s.flap_delivery->>'highest')
    )
    UPDATE result_streams s SET flap_delivery =
      (s.flap_delivery - 'highest' - 'impacts') ||
      jsonb_build_object('recipients',jsonb_build_object(owners.recipient,
        jsonb_build_object('highest',s.flap_delivery->'highest','impacts',s.flap_delivery->'impacts')))
    FROM owners WHERE owners.id=s.id
    """
  end

  def down do
    indexes("")
    execute "DROP FUNCTION mondek_recipient(text, jsonb)"
  end

  defp indexes(suffix) do
    for {name, fields, predicate} <- [
          {"occurrences_incident_id_kind_attention_revision_index",
           "incident_id,kind,attention_revision",
           "kind NOT IN ('flapping_started','flapping_ended')"},
          {"one_stability_boundary_per_episode_revision",
           "incident_id,kind,attention_revision,(payload->'flapping'->>'episode_id')",
           "kind IN ('flapping_started','flapping_ended')"},
          {"occurrences_condition_fact_id_index", "condition_fact_id",
           "condition_fact_id IS NOT NULL"},
          {"one_condition_resolution", "condition_incident_id",
           "condition_incident_id IS NOT NULL AND kind='resolved'"},
          {"occurrences_monitoring_incident_id_kind_attention_revision_inde",
           "monitoring_incident_id,kind,attention_revision", "true"}
        ] do
      execute "DROP INDEX #{name}"
      execute "CREATE UNIQUE INDEX #{name} ON occurrences (#{fields}#{suffix}) WHERE #{predicate}"
    end
  end
end
